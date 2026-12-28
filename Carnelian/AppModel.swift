import Foundation
import LocalAuthentication
import NetBirdKit
import Observation

/// An open connection. It exists only while the app is unlocked, so never keep a copy outside of a view.
struct ServerSession {
    let server: ServerRecord
    let client: APIClient
    let user: CurrentUser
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

        var isLocked: Bool {
            if case .locked = self { true } else { false }
        }
    }

    typealias TransportFactory = @MainActor (ServerAddress) throws(CertificatePinError) -> any HTTPTransport

    private(set) var phase = Phase.storageUnreadable

    /// Call `serversChanged()` after changing something here.
    let servers: ServerListStore

    var isUnlocking: Bool { appLock.state == .unlocking }
    var unlockProblem: UnlockProblem? { appLock.problem }

    var lockDelay: LockDelay {
        get { appLock.delay }
        set {
            newValue.store(in: defaults)
            appLock.delay = newValue
        }
    }

    private let appLock: AppLock
    @ObservationIgnored private let credentials: any CredentialStoring
    @ObservationIgnored private let transport: TransportFactory
    @ObservationIgnored private let defaults: UserDefaults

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
        now: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.servers = servers
        self.credentials = credentials
        self.transport = transport
        self.defaults = defaults
        appLock = AppLock(delay: .stored(in: defaults), authenticator: authenticator, now: now)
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
    /// A change the user confirmed before may still finish, with all its steps, because half a change is worse
    /// than none. Its result is not shown. A screen must not start a new change after the lock.
    func lock() { appLock.lock() }

    /// For the whole app, not for one of its windows.
    func didEnterBackground() { appLock.didEnterBackground() }

    func willEnterForeground() {
        decideLock()
        reload()
    }

    /// Has to run before any content shows again.
    func decideLock() {
        appLock.delay = .stored(in: defaults)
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
        let client: APIClient
        switch login {
        case .success(nil):
            phase = .signedOut(server)
            return
        case .success(let login?):
            do {
                client = APIClient(
                    address: address, credential: Credential.token(login.secret), isReadOnly: false, transport: try transport(address)
                )
            } catch .notAFingerprint {
                // A damaged pin confirms nothing.
                phase = .failed(server, .certificateRejected)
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
                phase = .ready(ServerSession(server: server, client: client, user: user))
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
        case .signedOut(let open), .connecting(let open), .failed(let open, _), .loginUnreadable(let open):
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
        case .failed(_, let error): .failed(server, error)
        case .ready(let session): .ready(ServerSession(server: server, client: session.client, user: session.user))
        case .noServer, .locked, .storageUnreadable, .chooseServer: phase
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
