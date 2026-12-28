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

/// What the app shows, and the only place that opens a server.
@Observable final class AppModel {
    enum Phase {
        /// The list was read and is empty.
        case noServer
        /// Say nothing about the servers here, not even how many there are.
        case locked
        /// The list or a login could not be read. The app is locked, and `reload()` tries again.
        case storageUnreadable
        /// No login on this device, and the server was not contacted.
        case signedOut(ServerRecord)
        case connecting(ServerRecord)
        /// The login is still stored, also after `.unauthorized`. `select(_:)` tries again.
        case failed(ServerRecord, APIError)
        case ready(ServerSession)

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
    @ObservationIgnored private var request: Task<Result<JSONValue, APIError>, Never>?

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

    func lock() { appLock.lock() }

    /// For the whole app, not for one of its windows.
    func didEnterBackground() { appLock.didEnterBackground() }

    func willEnterForeground() {
        decideLock()
        reload()
    }

    /// Has to run before any content shows again.
    func decideLock() { appLock.willEnterForeground() }

    private func openAfterUnlock() async {
        // Another window may have been first.
        guard phase.isLocked, appLock.state == .unlocked, let server = selected else { return }
        await connect(begin(server))
    }

    /// A write that was sent already runs on, because its result decides what the server has. Nobody sees it.
    private func closeSession() {
        attempt += 1
        request?.cancel()
        request = nil
        if case .storageUnreadable = phase { return }
        phase = servers.servers.isEmpty ? .noServer : .locked
    }

    // MARK: Connecting

    private func begin(_ server: ServerRecord) -> Int {
        attempt += 1
        request?.cancel()
        request = nil
        phase = .connecting(server)
        return attempt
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
                return giveUpOnStorage()
            }
        case .failure(.cancelled):
            return lock()
        case .failure:
            SafeLog.event("login unreadable")
            return giveUpOnStorage()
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

    /// Locks as well, so the next try starts with a new context in case this one was the trouble.
    private func giveUpOnStorage() {
        lock()
        phase = .storageUnreadable
    }

    // MARK: Servers

    /// Opens the server, or opens it again. While the app is locked it is only remembered for the unlock.
    func select(_ server: ServerRecord) async {
        // The caller's record can be older than the list.
        guard let current = servers.servers.first(where: { $0.id == server.id }) else { return serversChanged() }
        // Only the ID. UserDefaults is a plain file that ends up in backups.
        defaults.set(current.id.uuidString, forKey: Self.selectionKey)
        guard appLock.state == .unlocked else { return serversChanged() }
        await connect(begin(current))
    }

    /// Reads the list again, on every return to the app and when the user asks for it.
    func reload() {
        do {
            try servers.reload()
        } catch {
            SafeLog.event("server list unreadable")
            // An empty list may have been read wrongly. Anything else stays as it was.
            if case .noServer = phase { phase = .storageUnreadable }
            return
        }
        serversChanged()
    }

    /// Brings the phase in line with the list.
    func serversChanged() {
        guard let selected else {
            phase = .noServer
            return appLock.lock()
        }
        switch phase {
        case .locked:
            break
        case .noServer, .storageUnreadable:
            phase = .locked
        case .signedOut(let open), .connecting(let open), .failed(let open, _):
            follow(selected, from: open)
        case .ready(let session):
            follow(selected, from: session.server)
        }
    }

    private func follow(_ server: ServerRecord, from open: ServerRecord) {
        guard server != open else { return }
        guard server.id == open.id, server.address == open.address else {
            let mine = begin(server)
            Task { await connect(mine) }
            return
        }
        // Only the name changed, which is no reason to connect again.
        phase = switch phase {
        case .signedOut: .signedOut(server)
        case .connecting: .connecting(server)
        case .failed(_, let error): .failed(server, error)
        case .ready(let session): .ready(ServerSession(server: server, client: session.client, user: session.user))
        case .noServer, .locked, .storageUnreadable: phase
        }
    }

    private static let selectionKey = "selectedServerID"

    /// The remembered server, or the first one if that is gone.
    private var selected: ServerRecord? {
        let id = defaults.string(forKey: Self.selectionKey)
        return servers.servers.first { $0.id.uuidString == id } ?? servers.servers.first
    }
}
