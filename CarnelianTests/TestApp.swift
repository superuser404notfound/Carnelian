import Foundation
import LocalAuthentication
import NetBirdKit
import Security
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import Carnelian

let secret = StoredLogin(secret: "nbp_secret", tokenID: nil, expiresAt: nil)

func server(_ name: String, at host: String? = nil) throws -> ServerRecord {
    ServerRecord(id: UUID(), name: name, address: try ServerAddress(parsing: host ?? "\(name).example.com"))
}

/// Holds callers until it is opened, so a test decides when an answer arrives.
final class Gate {
    private(set) var arrivals = 0
    private var isOpen = true
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func close() { isOpen = false }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func pass() async {
        arrivals += 1
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func waitForArrival(_ count: Int = 1) async {
        await wait { arrivals >= count }
    }
}

/// Gives up after a while, so a broken app fails a test instead of stopping all of them. A Mac that starts a simulator can hold
/// up the main thread for longer than the limit, and then nothing had a turn yet. So a number of looks is needed too.
func wait(atMost limit: Duration = .seconds(5), _ isDone: () -> Bool) async {
    let end = ContinuousClock.now + limit
    var looks = 0
    while !isDone() {
        looks += 1
        guard ContinuousClock.now < end || looks < 100 else {
            Issue.record("Waited in vain")
            return
        }
        try? await Task.sleep(for: .milliseconds(2))
    }
}

/// Whether a form was still busy when it asked its next question. A yes in that moment would be dropped. Nil if it did not ask.
func wasBusy(at count: () -> Int, _ isBusy: @escaping @MainActor () -> Bool) -> () -> Bool? {
    final class Found { var isBusy: Bool? }
    let found = Found()
    withObservationTracking { _ = count() } onChange: { MainActor.assumeIsolated { found.isBusy = isBusy() } }
    return { found.isBusy }
}

/// A view in a window of its own. The caller hides it at the end.
func show(_ view: some View, width: CGFloat = 390, height: CGFloat = 600) throws -> UIWindow {
    let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: width, height: height)
    window.rootViewController = UIHostingController(rootView: view)
    window.isHidden = false
    return window
}

/// The first scroll view, from the outside in, that fits. Not with `lazy.compactMap` and `first`: that looks at every
/// match twice, which doubles on each level and blocked the main thread for seconds.
func scrollView(in view: UIView, where fits: (UIScrollView) -> Bool) -> UIScrollView? {
    if let found = view as? UIScrollView, fits(found) { return found }
    for part in view.subviews {
        if let found = scrollView(in: part, where: fits) { return found }
    }
    return nil
}

final class FakeAuthenticator: Authenticating {
    var outcome = AuthenticationOutcome.success
    let gate = Gate()
    private(set) var contexts: [LAContext] = []

    func authenticate(_ context: LAContext) async -> AuthenticationOutcome {
        contexts.append(context)
        let outcome = outcome
        await gate.pass()
        return outcome
    }
}

nonisolated final class FakeCredentials: CredentialStoring {
    private struct State {
        var logins: [ServerAddress: StoredLogin] = [:]
        var failures: [ServerAddress: CredentialError] = [:]
        var failure: CredentialError?
        var loads: [ObjectIdentifier] = []
        var saveFailure: CredentialError?
        var saveCount = 0
        var deleteCount = 0
    }

    private let state = Mutex(State())
    let gate: Gate

    init(gate: Gate) { self.gate = gate }

    var loads: [ObjectIdentifier] { state.withLock { $0.loads } }
    var saveCount: Int { state.withLock { $0.saveCount } }
    var deleteCount: Int { state.withLock { $0.deleteCount } }
    func put(_ login: StoredLogin?, for address: ServerAddress) { state.withLock { $0.logins[address] = login } }
    func login(for address: ServerAddress) -> StoredLogin? { state.withLock { $0.logins[address] } }
    func failSaves(_ failure: CredentialError?) { state.withLock { $0.saveFailure = failure } }
    func fail(_ failure: CredentialError?) { state.withLock { $0.failure = failure } }
    func fail(_ failure: CredentialError?, for address: ServerAddress) { state.withLock { $0.failures[address] = failure } }

    func save(_ login: StoredLogin, for address: ServerAddress) throws(CredentialError) {
        let failure = state.withLock {
            $0.saveCount += 1
            if $0.saveFailure == nil { $0.logins[address] = login }
            return $0.saveFailure
        }
        if let failure { throw failure }
    }

    func load(for address: ServerAddress, context: LAContext) async throws(CredentialError) -> StoredLogin? {
        let context = ObjectIdentifier(context)
        let (login, failure) = state.withLock {
            $0.loads.append(context)
            return ($0.logins[address], $0.failures[address] ?? $0.failure)
        }
        await gate.pass()
        if let failure { throw failure }
        return login
    }

    func delete(for address: ServerAddress) throws(CredentialError) {
        state.withLock {
            $0.deleteCount += 1
            $0.logins[address] = nil
        }
    }
}

nonisolated final class FakeTransport: HTTPTransport {
    private let state = Mutex((status: 200, body: #"{"id":"user-one"}"#, hosts: [String]()))
    let gate: Gate

    init(gate: Gate) { self.gate = gate }

    var hosts: [String] { state.withLock { $0.hosts } }
    func answer(_ status: Int, _ body: String = "{}") { state.withLock { ($0.status, $0.body) = (status, body) } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let (status, body) = state.withLock {
            $0.hosts.append(url.host() ?? "")
            return ($0.status, $0.body)
        }
        await gate.pass()
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (Data(body.utf8), response)
    }
}

/// Moves only when a test says so.
nonisolated final class TestClock: Sendable {
    private let time = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { time.withLock { $0 } }
    func wait(_ duration: Duration) { time.withLock { $0 += duration } }
}

final class FakeBackgroundTime: BackgroundTime {
    private(set) var began = 0
    private(set) var open: Set<UIBackgroundTaskIdentifier> = []
    private var onExpiry: () -> Void = {}

    func begin(onExpiry: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        began += 1
        self.onExpiry = onExpiry
        let task = UIBackgroundTaskIdentifier(rawValue: began)
        open.insert(task)
        return task
    }

    func end(_ task: UIBackgroundTaskIdentifier) {
        if open.remove(task) == nil { Issue.record("Ended twice, which could end the one of somebody else") }
    }

    func expire() { onExpiry() }
}

/// An app with its own keychain, settings and clock.
final class TestApp {
    let suite = "AppLockTests.\(UUID())"
    let defaults: UserDefaults
    let keychain = FakeKeychain()
    let authenticator = FakeAuthenticator()
    let credentials: FakeCredentials
    let transport: FakeTransport
    let list: ServerListStore
    let clock = TestClock()
    let background = FakeBackgroundTime()
    private(set) lazy var changes = ConfirmedChanges(background: background) { [clock] in clock.now }
    private(set) lazy var model = makeModel()

    /// The servers get a login unless they are in `signedOut`.
    init(_ servers: [ServerRecord] = [], signedOut: [ServerRecord] = [], delay: LockDelay? = nil) throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        credentials = FakeCredentials(gate: Gate())
        transport = FakeTransport(gate: Gate())
        list = ServerListStore(credentials: credentials, keychain: keychain, defaults: defaults)
        for server in servers + signedOut { try list.add(server) }
        for server in servers { credentials.put(secret, for: server.address) }
        if let delay { try LockDelayStore(keychain: keychain).write(delay) }
    }

    isolated deinit { defaults.removePersistentDomain(forName: suite) }

    func makeModel() -> AppModel {
        AppModel(
            servers: list,
            credentials: credentials,
            authenticator: authenticator,
            transport: { [transport] _ in transport },
            defaults: defaults,
            keychain: keychain,
            changes: changes,
            now: { [clock] in clock.now }
        )
    }

    func wait(_ duration: Duration) { clock.wait(duration) }

    func goAway(for duration: Duration) {
        model.didEnterBackground()
        wait(duration)
        model.willEnterForeground()
    }

    /// A server from another device, as iCloud Keychain delivers it.
    func arrives(_ server: ServerRecord) throws {
        keychain.insert([
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "de.superuser404.Carnelian.servers",
            kSecAttrAccount as String: server.id.uuidString, kSecAttrSynchronizable as String: true,
            kSecValueData as String: try JSONEncoder().encode(server),
        ])
    }

    /// The same server, added on another device as well. The lower ID wins the merge.
    func twinArrives(of server: ServerRecord) throws -> ServerRecord {
        let id = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000000"))
        let twin = ServerRecord(id: id, name: server.name, address: server.address)
        try arrives(twin)
        return twin
    }

    func setSyncSwitch(_ text: String) {
        keychain.insert([
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "de.superuser404.Carnelian.server-sync",
            kSecAttrAccount as String: "sync", kSecAttrSynchronizable as String: false, kSecValueData as String: Data(text.utf8),
        ])
    }

    func breakKeychain() { keychain.fail { _, _ in errSecInteractionNotAllowed } }
}

extension AppModel.Phase {
    /// Phases with a session cannot be compared, so tests compare this.
    var text: String {
        switch self {
        case .noServer: "noServer"
        case .locked: "locked"
        case .storageUnreadable: "storageUnreadable"
        case .chooseServer: "chooseServer"
        case .certificateDamaged(let server): "certificateDamaged \(server.name)"
        case .loginUnreadable(let server): "loginUnreadable \(server.name)"
        case .signedOut(let server): "signedOut \(server.name)"
        case .connecting(let server): "connecting \(server.name)"
        case .failed(let server, let error): "failed \(server.name) \(error)"
        case .ready(let session): "ready \(session.server.name) \(session.user.id)"
        }
    }
}

func isInvalidated(_ context: LAContext) -> Bool {
    var error: NSError?
    _ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    return error?.code == LAError.invalidContext.rawValue
}
