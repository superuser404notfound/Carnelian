import Foundation
import LocalAuthentication
import NetBirdKit
import Observation
import Security

/// An open connection. It exists only while the app is unlocked, so never keep a copy outside of a view.
struct ServerSession: Identifiable {
    /// Stays the same while the connection does, also when the server gets another name.
    let id = UUID()
    fileprivate(set) var server: ServerRecord
    /// Refuses every change by itself while the server is read-only.
    let client: APIClient
    let user: CurrentUser
    /// For the screens. Use `allows(_:_:)` to decide what to offer.
    fileprivate(set) var isReadOnly: Bool
    /// Every screen has to read through this, so nothing goes on after a lock or a switch.
    let reads = SessionReads()
    /// Every confirmed change has to run through this.
    let changes: ConfirmedChanges
    let dashboard: Dashboard
    /// The access token the app made for itself and signs in with. Nil for a pasted one, nobody knows which that is.
    let ownTokenID: AccessToken.ID?

    fileprivate init(
        server: ServerRecord, client: APIClient, user: CurrentUser, isReadOnly: Bool, changes: ConfirmedChanges, dashboard: Dashboard,
        ownTokenID: AccessToken.ID?
    ) {
        self.server = server
        self.client = client
        self.user = user
        self.isReadOnly = isReadOnly
        self.changes = changes
        self.dashboard = dashboard
        self.ownTokenID = ownTokenID
    }

    fileprivate func renamed(_ server: ServerRecord) -> Self {
        var session = self
        session.server = server
        return session
    }

    func allows(_ operation: Permissions.Operation, _ area: Area) -> Bool { allows(operation, module: area.module) }

    /// For what has no area of its own in the menu.
    func allows(_ operation: Permissions.Operation, module: String) -> Bool {
        (operation == .read || !isReadOnly) && user.permissions.allows(operation, module)
    }
}

/// What this device holds for a server.
enum LoginState: Equatable {
    case signedOut
    /// Also while the app is locked.
    case unreadable
    /// Only the app's own token may be deleted on the server.
    case signedIn(isOwnToken: Bool, expiresAt: Date?)
}

/// Why somebody is still signed in after wanting to sign out.
enum SignOutProblem: Error, Equatable {
    /// Nil if the server gave no answer, but still accepts the token.
    case tokenNotDeleted(APIError?)
    /// The token may be gone or not.
    case noAnswer
    /// The keychain did not hand out or delete the login.
    case storage
}

/// Why a server is still in the list after wanting to remove it.
enum RemovalProblem: Error, Equatable {
    /// The app's own token may still be on the server, and nobody else knows it. Nothing was removed.
    case token(SignOutProblem)
    case list(ServerListError)
}

/// Holds something that a lock has to take away.
protocol LockObserving: AnyObject {
    func appDidLock()
}

/// What the app shows, and the only place that opens a server.
@Observable final class AppModel {
    enum Phase {
        /// The list was read and is empty.
        case noServer
        /// Say nothing about the servers here, not even how many there are.
        case locked
        /// It is not known which servers there are. The app is locked, and `reload()` tries again.
        case storageUnreadable
        /// Several servers, and none of them was chosen on this device or the chosen one is gone.
        case chooseServer
        /// No login on this device, and the server was not contacted.
        case signedOut(ServerRecord)
        case connecting(ServerRecord)
        /// The login is still stored, also after `.unauthorized`. `select(_:)` tries again.
        case failed(ServerRecord, APIError)
        case ready(ServerSession)

        /// The login or the confirmed certificate is stored, but the keychain did not hand it out.
        /// `retryLogin()` tries again.
        case loginUnreadable(ServerRecord)

        /// What the device stored about the confirmed certificate is no fingerprint. Trying again changes nothing.
        case certificateDamaged(ServerRecord)

        var isLocked: Bool {
            if case .locked = self { true } else { false }
        }

        /// The open server, or the one that could not be opened.
        var server: ServerRecord? {
            switch self {
            case .noServer, .locked, .storageUnreadable, .chooseServer: nil
            case .signedOut(let server), .connecting(let server), .failed(let server, _), .loginUnreadable(let server), .certificateDamaged(let server): server
            case .ready(let session): session.server
            }
        }
    }

    typealias TransportFactory = @MainActor (ServerAddress) throws(CertificatePinError) -> any HTTPTransport

    private(set) var phase = Phase.storageUnreadable {
        didSet {
            // Here, so that no way out of a session can forget it.
            guard case .ready(let old) = oldValue else { return }
            if case .ready(let new) = phase, new.id == old.id { return }
            old.reads.end()
        }
    }

    /// Call `serversChanged()` after changing something here.
    let servers: ServerListStore
    let changes: ConfirmedChanges

    var isUnlocking: Bool { appLock.state == .unlocking }
    var unlockProblem: UnlockProblem? { appLock.problem }

    var lockDelay: LockDelay { appLock.delay }

    /// After an error the old one still counts.
    func setLockDelay(_ delay: LockDelay) throws(CertificatePinError) {
        try lockDelays.write(delay)
        appLock.delay = delay
    }

    private let appLock: AppLock
    @ObservationIgnored private let credentials: any CredentialStoring
    @ObservationIgnored private let transport: TransportFactory
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let lockDelays: LockDelayStore

    /// Goes up with every lock and every new connection. Whoever waited and finds another number is too late.
    @ObservationIgnored private var attempt = 0
    /// The chosen server as the list last had it. It outlives a lock, because after a merge with a server from
    /// another device only the address tells which one it was.
    @ObservationIgnored private var chosen: ServerRecord?
    /// False until the list was read, and again if an empty one can no longer be read.
    @ObservationIgnored private var isListKnown = false
    @ObservationIgnored private var request: Task<Result<JSONValue, APIError>, Never>?
    @ObservationIgnored private let lockObservers = NSHashTable<AnyObject>.weakObjects()

    init(
        servers: ServerListStore,
        credentials: any CredentialStoring,
        authenticator: any Authenticating = DeviceAuthenticator(),
        transport: @escaping TransportFactory = AppModel.pinnedTransport,
        defaults: UserDefaults = .standard,
        keychain: any KeychainAccess = SystemKeychain(),
        changes: ConfirmedChanges = ConfirmedChanges(),
        now: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.servers = servers
        self.credentials = credentials
        self.transport = transport
        self.defaults = defaults
        self.changes = changes
        lockDelays = LockDelayStore(keychain: keychain)
        appLock = AppLock(delay: lockDelays.read(), authenticator: authenticator, now: now)
        appLock.onLock = { [unowned self] in closeSession() }
        reload()
    }

    static func pinnedTransport(for address: ServerAddress) throws(CertificatePinError) -> any HTTPTransport {
        URLSessionTransport(address: address, pinnedFingerprint: try CertificatePins().fingerprint(for: address))
    }

    // MARK: Lock

    func unlock() async {
        guard phase.isLocked else { return }
        await appLock.unlock()
        await openAfterUnlock()
    }

    func unlockByItself() async {
        guard phase.isLocked else { return }
        await appLock.unlockByItself()
        await openAfterUnlock()
    }

    /// Closes the session and forgets the login.
    ///
    /// A change the user confirmed before may still finish within `ConfirmedChanges.limit`, because half a change is
    /// worse than none. If its page is gone, a note after the unlock says what came of it. A screen must not start a
    /// new change after the lock.
    func lock() { appLock.lock() }

    /// For the whole app, not for one of its windows.
    func didEnterBackground() { appLock.didEnterBackground() }

    func willEnterForeground() {
        decideLock()
        reload()
    }

    /// Has to run before any content shows again.
    func decideLock() {
        appLock.delay = lockDelays.read()
        appLock.willEnterForeground()
    }

    /// Told before `lock()` returns, for as long as the observer lives. Without a server there is no lock screen, but
    /// the time in the background counts all the same.
    func observeLocks(_ observer: any LockObserving) { lockObservers.add(observer) }

    private func openAfterUnlock() async {
        // Another window may have been first.
        guard phase.isLocked, appLock.state == .unlocked else { return }
        if let mine = beginWithoutAsking() { await connect(mine) }
    }

    private func closeSession() {
        endAttempt()
        for case let observer as any LockObserving in lockObservers.allObjects { observer.appDidLock() }
        if case .storageUnreadable = phase { return }
        phase = servers.servers.isEmpty ? phaseWithoutServers : .locked
    }

    // MARK: Connecting

    private func endAttempt() {
        attempt += 1
        request?.cancel()
        request = nil
    }

    private func begin(_ server: ServerRecord) -> Int {
        endAttempt()
        remember(server)
        phase = .connecting(server)
        return attempt
    }

    /// Never picks one of several servers. Nil if the user has to.
    private func beginWithoutAsking() -> Int? {
        let list = servers.servers
        if let server = chosen ?? (list.count == 1 ? list.first : nil) { return begin(server) }
        endAttempt()
        phase = .chooseServer
        return nil
    }

    /// The server of this attempt as the list has it now, or nil if the attempt is over.
    private func server(of mine: Int) -> ServerRecord? {
        guard mine == attempt, case .connecting(let server) = phase else { return nil }
        return server
    }

    private func connect(_ mine: Int) async {
        guard let address = server(of: mine)?.address, let context = appLock.openContext else { return }

        let login = await load(for: address, context: context)
        guard let server = server(of: mine) else { return }
        let readOnly = servers.readOnly
        let client: APIClient, ownTokenID: AccessToken.ID?
        switch login {
        case .success(nil):
            phase = .signedOut(server)
            return
        case .success(let login?):
            ownTokenID = login.tokenID
            do {
                client = APIClient(
                    address: address, credential: Credential.token(login.secret),
                    isReadOnly: readOnly.isOn(for: address), transport: try transport(address)
                )
            } catch .notAFingerprint {
                // A damaged pin confirms nothing.
                phase = .certificateDamaged(server)
                return
            } catch {
                SafeLog.event("certificate pin unreadable")
                phase = .loginUnreadable(server)
                return
            }
        case .failure:
            // Also `.cancelled`: the user did unlock the app, so locking it again would explain nothing.
            SafeLog.event("login unreadable")
            phase = .loginUnreadable(server)
            return
        }

        let request = Task { () -> Result<JSONValue, APIError> in
            do throws(APIError) {
                return .success(try await client.get("/api/users/current"))
            } catch {
                return .failure(error)
            }
        }
        self.request = request
        let answer = await request.value
        guard let server = self.server(of: mine) else { return }
        self.request = nil
        switch answer {
        case .success(let raw):
            if let user = CurrentUser(raw: raw) {
                phase = .ready(ServerSession(
                    server: server, client: client, user: user, isReadOnly: readOnly.isOn(for: address), changes: changes,
                    dashboard: Dashboard(server: address, addresses: servers.dashboards), ownTokenID: ownTokenID
                ))
            } else {
                phase = .failed(server, .unexpectedResponse)
            }
        case .failure(let error):
            phase = .failed(server, error)
        }
    }

    /// The saved login, if the unlock that opened the app still gives it out. Never asks the user.
    func openLogin(for address: ServerAddress) async -> StoredLogin? {
        guard let context = appLock.openContext, case .success(let login) = await load(for: address, context: context) else { return nil }
        return login
    }

    /// In a task of its own: cancelling a load closes the context for good, and the caller may be a view
    /// that just went away.
    private func load(for address: ServerAddress, context: LAContext) async -> Result<StoredLogin?, CredentialError> {
        await Task { [credentials] in
            do throws(CredentialError) {
                return .success(try await credentials.load(for: address, context: context))
            } catch {
                return .failure(error)
            }
        }.value
    }

    /// Asks for Face ID again, in case the context of the unlock was the trouble.
    func retryLogin() async {
        guard case .loginUnreadable(let server) = phase else { return }
        let mine = begin(server)
        if await appLock.renew(ifStillWanted: { mine == attempt }) {
            await connect(mine)
        } else if let server = self.server(of: mine) {
            phase = .loginUnreadable(server)
        }
    }

    // MARK: Servers

    /// Opens the server, or opens it again. While the app is locked it is only remembered for the unlock.
    func select(_ server: ServerRecord) async {
        // The caller's record can be older than the list.
        guard let current = servers.servers.first(where: { $0.id == server.id }) else { return serversChanged() }
        guard appLock.state == .unlocked else {
            remember(current)
            return serversChanged()
        }
        await connect(begin(current))
    }

    /// Reads the list again, on every return to the app and when the user asks for it.
    func reload() {
        do {
            try servers.reload()
        } catch {
            SafeLog.event("server list unreadable")
            // An empty list may have been read wrongly. Anything else stays as it was.
            if servers.servers.isEmpty { isListKnown = false }
            if case .noServer = phase { phase = .storageUnreadable }
            return
        }
        isListKnown = true
        serversChanged()
    }

    /// Brings the phase in line with the list.
    func serversChanged() {
        guard !servers.servers.isEmpty else {
            phase = phaseWithoutServers
            // Every return to the app comes through here, and only a real lock may take away what was typed.
            if appLock.state != .locked { appLock.lock() }
            return
        }
        // Whoever added a server has read the list.
        isListKnown = true
        findChosen()
        switch phase {
        case .locked:
            break
        case .noServer, .storageUnreadable:
            phase = .locked
        case .chooseServer:
            connectWithoutAsking()
        case .signedOut(let open), .connecting(let open), .failed(let open, _), .loginUnreadable(let open), .certificateDamaged(let open):
            follow(from: open)
        case .ready(let session):
            follow(from: session.server)
        }
    }

    private var phaseWithoutServers: Phase {
        isListKnown && !servers.isSyncSwitchDamaged ? .noServer : .storageUnreadable
    }

    private func connectWithoutAsking() {
        guard let mine = beginWithoutAsking() else { return }
        Task { await connect(mine) }
    }

    private func follow(from open: ServerRecord) {
        guard let server = chosen, server.address == open.address else { return connectWithoutAsking() }
        guard server != open else { return }
        // Another name, or the ID it got in a merge. The login belongs to the address, so the session stays.
        phase = switch phase {
        case .signedOut: .signedOut(server)
        case .connecting: .connecting(server)
        case .loginUnreadable: .loginUnreadable(server)
        case .certificateDamaged: .certificateDamaged(server)
        case .failed(_, let error): .failed(server, error)
        case .ready(let session): .ready(session.renamed(server))
        case .noServer, .locked, .storageUnreadable, .chooseServer: phase
        }
    }

    // MARK: Changing servers

    func rename(_ server: ServerRecord, to name: String) throws(ServerListError) {
        defer { serversChanged() }
        do throws(ServerListError) {
            // The caller's record can be older than the list, and this must not bring back an earlier address.
            try servers.reload()
            guard var current = servers.servers.first(where: { $0.id == server.id }) else { throw .keychain(errSecItemNotFound) }
            current.name = name
            try servers.update(current)
        } catch {
            try? servers.reload()
            throw error
        }
    }

    /// Throws only if the server is still in the list. What else is left to do, the next reload finishes.
    func remove(_ server: ServerRecord, everywhere: Bool) throws(ServerListError) {
        defer { serversChanged() }
        do throws(ServerListError) {
            try servers.remove(server, everywhere: everywhere)
        } catch {
            guard !servers.servers.contains(where: { $0.id == server.id }) else { throw error }
            SafeLog.event("server removed with leftovers")
        }
    }

    /// With `deletingToken`, the app's own token goes first and the server stays everywhere if that fails. Read-only
    /// mode does not stop this, like signing out.
    func remove(_ server: ServerRecord, everywhere: Bool, deletingToken: Bool) async throws(RemovalProblem) {
        // Before the token goes for nothing.
        guard !everywhere || servers.isSyncOn else { throw .list(.syncIsOff) }
        if deletingToken {
            do throws(SignOutProblem) {
                try await signOut(of: server, deletingToken: true)
            } catch {
                throw .token(error)
            }
        }
        do throws(ServerListError) {
            // Meanwhile another device can have given it another ID, and nothing tells the list about that.
            try servers.reload()
            let list = servers.servers
            let current = list.first { $0.id == server.id } ?? list.first { $0.address == server.address } ?? server
            try remove(current, everywhere: everywhere)
        } catch {
            throw .list(error)
        }
    }

    /// Also repairs a damaged switch.
    func setSync(_ isOn: Bool) throws(ServerListError) {
        defer { serversChanged() }
        try servers.setSync(isOn)
    }

    /// Goes up when a switch of a server changes. The switches are not observable themselves.
    private var flagChanges = 0

    func isReadOnly(_ server: ServerRecord) -> Bool {
        _ = flagChanges
        return servers.readOnly.isOn(for: server.address)
    }

    /// Counts at once, also for the open session and everybody who holds its client.
    func setReadOnly(_ isOn: Bool, for server: ServerRecord) throws(CertificatePinError) {
        try servers.readOnly.set(isOn, for: server.address)
        flagChanges += 1
        if case .ready(var session) = phase, session.server.address == server.address {
            session.isReadOnly = isOn
            phase = .ready(session)
        }
    }

    /// Whether an access token the app used before may still exist on the server. Stays until the user has read it.
    func mayHaveOldToken(at address: ServerAddress) -> Bool {
        _ = flagChanges
        return servers.oldTokens.isOn(for: address)
    }

    func noteOldToken(_ mayRemain: Bool, at address: ServerAddress) {
        do {
            try servers.oldTokens.set(mayRemain, for: address)
        } catch {
            SafeLog.event("note about an old token not stored")
        }
        flagChanges += 1
    }

    /// Connects again if this is the open server, or the one that could not be opened.
    func reopen(_ address: ServerAddress) async {
        guard let server = phase.server, server.address == address else { return }
        await select(server)
    }

    // MARK: Login

    func loginState(of server: ServerRecord) async -> LoginState {
        guard let context = appLock.openContext else { return .unreadable }
        return switch await load(for: server.address, context: context) {
        case .success(nil): .signedOut
        case .success(let login?): .signedIn(isOwnToken: login.tokenID != nil, expiresAt: login.expiresAt)
        case .failure: .unreadable
        }
    }

    /// With `deletingToken`, the token goes first and the login stays if that fails, because nobody else could delete
    /// it. Read-only mode does not stop this: it is the app's own token, and the user asked for it.
    func signOut(of server: ServerRecord, deletingToken: Bool) async throws(SignOutProblem) {
        let address = server.address
        if deletingToken {
            // The settings stay open over a lock and show what came of it.
            try await changes.run { deadline throws(SignOutProblem) in try await deleteOwnToken(at: address, until: deadline) }
        }
        do {
            try credentials.delete(for: address)
        } catch {
            throw .storage
        }
        guard let open = phase.server, open.address == address else { return }
        endAttempt()
        phase = .signedOut(open)
    }

    private func deleteOwnToken(at address: ServerAddress, until deadline: WriteDeadline) async throws(SignOutProblem) {
        guard let login = await openLogin(for: address), login.tokenID != nil, let transport = try? transport(address)
        else { throw .storage }
        do throws(APIError) {
            try await TokenIssuer(transport: transport, deadline: deadline).deleteOwnToken(login, address: address)
        } catch .outcomeUnknown {
            let client = APIClient(address: address, credential: Credential.token(login.secret), isReadOnly: true, transport: transport)
                .limited(by: deadline)
            do throws(APIError) {
                _ = try await client.get("/api/users/current")
            } catch .unauthorized {
                // The deletion without an answer did work.
                return
            } catch {
                throw .noAnswer
            }
            throw .tokenNotDeleted(nil)
        } catch {
            throw .tokenNotDeleted(error)
        }
    }

    // MARK: The chosen server

    private static let selectionKey = "selectedServerID"

    /// Follows it by its ID, then by its address.
    private func findChosen() {
        let list = servers.servers
        guard let old = chosen else {
            let id = defaults.string(forKey: Self.selectionKey)
            chosen = list.first { $0.id.uuidString == id }
            return
        }
        chosen = nil
        if let new = list.first(where: { $0.id == old.id }) ?? list.first(where: { $0.address == old.address }) { remember(new) }
    }

    private func remember(_ server: ServerRecord) {
        chosen = server
        // Only the ID. UserDefaults is a plain file that ends up in backups.
        defaults.set(server.id.uuidString, forKey: Self.selectionKey)
    }
}
