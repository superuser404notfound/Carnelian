import Foundation
import Network
import Security
import Synchronization
import Testing
import UserNotifications
@testable import Carnelian
@testable import NetBirdKit

/// Self-signed, made for these tests. Nobody has the key.
let testCertificate: CertificateSummary = {
    let der = Data(base64Encoded: """
    MIIBJDCBzAIJAOv6wgBfPr2LMAoGCCqGSM49BAMCMBsxGTAXBgNVBAMMEFRlc3QgY2VydGlmaWNhdGUwHhcNMjYxMjI4MDIxNTIw\
    WhcNMzYxMjI1MDIxNTIwWjAbMRkwFwYDVQQDDBBUZXN0IGNlcnRpZmljYXRlMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEAK4s\
    wYjJPAUkdp93EFTwo4sBYeyydnEQXaIjTAwqiT95nTmb21RLWmL11c+Zb8hhnbeRAf+/MzrpxoLuEv0ccjAKBggqhkjOPQQDAgNH\
    ADBEAiAINVnJE1qWITSCVnJ0VxmrQDrbVLD1dA7WSFFW+WXwwgIgWRyLRVP7jT0pL+D08Zmq+GTrKEScJo4zhwsGrSQ45e0=
    """)!
    return CertificateSummary(SecCertificateCreateWithData(nil, der as CFData)!)
}()

/// What a `FakeServer` shows unless it is told otherwise.
nonisolated let trustedCertificate = Array(repeating: "5A", count: 32).joined(separator: ":")

nonisolated let userOne = #"{"id":"user-one"}"#

/// One NetBird server with answers per path. It also plays the certificate check of the real transport.
nonisolated final class FakeServer: Sendable {
    struct Sent {
        let line: String
        let authorization: String?
        let body: String
        let pin: String?
    }

    private struct State {
        var certificate = trustedCertificate
        var isTrusted = true
        var answers: [String: (status: Int, body: String)] = [
            "GET /api/instance": (200, #"{"setup_required":false}"#),
            "GET /api/users/current": (200, userOne),
        ]
        var failures: [String: (error: any Error, after: String?)] = [:]
        var later: [String: (line: String, status: Int, body: String)] = [:]
        var gates: [String: (gate: Gate, onCancel: @Sendable () -> Void)] = [:]
        var revoked: Set<String> = []
        var sent: [Sent] = []
    }

    private let state = Mutex(State())

    var sent: [Sent] { state.withLock { $0.sent } }
    var lines: [String] { sent.map(\.line) }
    func show(_ certificate: String, isTrusted: Bool = false) { state.withLock { ($0.certificate, $0.isTrusted) = (certificate, isTrusted) } }
    func answer(_ line: String, _ status: Int = 200, _ body: String = "{}") { state.withLock { $0.answers[line] = (status, body) } }
    /// The answer to `line` from the moment `other` arrives, whatever comes of that one.
    func answer(_ line: String, _ status: Int = 200, _ body: String = "{}", onceSent other: String) {
        state.withLock { $0.later[other] = (line, status, body) }
    }
    /// The answer waits until the gate opens.
    func hold(_ line: String, at gate: Gate, onCancel: @escaping @Sendable () -> Void = {}) {
        state.withLock { $0.gates[line] = (gate, onCancel) }
    }
    func revoke(_ token: String) { state.withLock { _ = $0.revoked.insert("Token \(token)") } }
    func stopFailing(_ line: String) { state.withLock { $0.failures[line] = nil } }
    /// With `other`, only once that was sent.
    func fail(_ line: String, _ error: any Error, after other: String? = nil) { state.withLock { $0.failures[line] = (error, other) } }

    func offerBrowserLogin(at origin: String, authorizeAt other: String? = nil) {
        let expiry = Date(timeIntervalSinceNow: 90 * 86400).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        answer("GET /oauth2/.well-known/openid-configuration", 200, """
            {"issuer":"\(origin)/oauth2","authorization_endpoint":"\(other ?? origin)/oauth2/auth",\
            "token_endpoint":"\(origin)/oauth2/token"}
            """)
        answer("POST /oauth2/token", 200, #"{"access_token":"the-jwt","id_token":"id-jwt","refresh_token":"never-use"}"#)
        answer("POST /api/users/user-one/tokens", 200, """
            {"plain_token":"nbp_own","personal_access_token":{"id":"token-one","name":"x","expiration_date":"\(expiry)"}}
            """)
        answer("DELETE /api/users/user-one/tokens/token-one")
    }

    func transport(for address: ServerAddress, pin: String?) -> any HTTPTransport { Transport(server: self, address: address, pin: pin) }

    private struct Transport: HTTPTransport {
        let server: FakeServer
        let address: ServerAddress
        let pin: String?

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            try #require(address.isOrigin(of: url))
            let line = "\(request.httpMethod ?? "GET") \(url.path())"
            let answer = try server.state.withLock { state in
                let verdict = certificateVerdict(isSystemTrusted: state.isTrusted, presented: state.certificate, pinned: pin)
                if case .refused(let reason) = verdict { throw reason }
                // What App Transport Security does.
                if !state.isTrusted, !address.allowsFingerprintConfirmation { throw APIError.certificateRejected }
                state.sent.append(Sent(
                    line: line,
                    authorization: request.value(forHTTPHeaderField: "Authorization"),
                    body: request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "",
                    pin: pin
                ))
                if let next = state.later.removeValue(forKey: line) { state.answers[next.line] = (next.status, next.body) }
                if let failure = state.failures[line], failure.after.map({ other in state.sent.contains { $0.line == other } }) ?? true {
                    throw failure.error
                }
                if state.revoked.contains(request.value(forHTTPHeaderField: "Authorization") ?? "") { return (status: 401, body: "{}") }
                return state.answers[line] ?? (404, #"{"message":"not found"}"#)
            }
            if let (gate, onCancel) = server.state.withLock({ $0.gates[line] }) {
                await withTaskCancellationHandler { await gate.pass() } onCancel: { onCancel() }
            }
            return (Data(answer.body.utf8), HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: nil)!)
        }
    }
}

/// Plays the browser. By default the user signs in and the server sends him back to this device.
final class FakeSheet: LoginSheet {
    private(set) var opened: [URL] = []
    private(set) var isDone = false
    var act: (FakeSheet, URL) async throws(LoginSheetError) -> URL = { sheet, url async throws(LoginSheetError) in
        try await sheet.follow(url)
    }

    func open(_ url: URL, callbackScheme: String) async throws(LoginSheetError) -> URL {
        opened.append(url)
        defer { isDone = true }
        return try await act(self, url)
    }

    /// Stays open until the user closes it, or the app does.
    static func waitForDismissal() async throws(LoginSheetError) -> URL {
        try? await Task.sleep(for: .seconds(30))
        throw .dismissed
    }

    func follow(_ url: URL, code: String = "the-code") async throws(LoginSheetError) -> URL {
        let answer = await rawRequest("GET /?code=\(code)&state=\(url.query("state")) HTTP/1.1", to: url.redirectPort)
        guard let location = answer.header("Location"), let callback = URL(string: location) else { throw .failed }
        return callback
    }
}

extension URL {
    func query(_ name: String) -> String {
        URLComponents(url: self, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value ?? ""
    }

    var redirectPort: UInt16 { UInt16(URL(string: query("redirect_uri"))?.port ?? 0) }
}

extension String {
    func header(_ name: String) -> String? {
        split(separator: "\r\n").first { $0.hasPrefix("\(name): ") }.map { String($0.dropFirst(name.count + 2)) }
    }
}

private nonisolated func readOn(_ connection: NWConnection, into chunk: AsyncStream<Data>.Continuation) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
        if let data { chunk.yield(data) }
        if isComplete || error != nil { chunk.finish() } else { readOn(connection, into: chunk) }
    }
}

/// App Transport Security keeps URLSession in the app from plain HTTP, the browser is not bound by that.
func rawRequest(_ line: String, headers: String? = nil, to port: UInt16, at host: NWEndpoint.Host = "127.0.0.1") async -> String {
    let connection = NWConnection(host: host, port: NWEndpoint.Port(rawValue: port) ?? 1, using: .tcp)
    let (chunks, chunk) = AsyncStream.makeStream(of: Data.self)
    connection.stateUpdateHandler = { state in
        switch state {
        case .waiting, .failed, .cancelled: chunk.finish()
        default: break
        }
    }
    connection.start(queue: .global())
    let text = "\(line)\r\n\(headers ?? "Host: localhost:\(port)\r\n")\r\n"
    connection.send(content: Data(text.utf8), completion: .idempotent)
    readOn(connection, into: chunk)
    let limit = Task {
        try await Task.sleep(for: .seconds(5))
        chunk.finish()
    }
    var answer = Data()
    for await data in chunks { answer += data }
    limit.cancel()
    connection.cancel()
    return String(decoding: answer, as: UTF8.self)
}

/// Another app that uses the port. The system lets go of a closed one only a moment later, so this tries for a while.
func occupy(_ port: UInt16, at host: NWEndpoint.Host = .ipv4(.loopback)) async throws -> NWListener {
    for _ in 0..<100 {
        if let listener = try? await listen(on: port, at: host) { return listener }
        try await Task.sleep(for: .milliseconds(20))
    }
    return try await listen(on: port, at: host)
}

private func listen(on port: UInt16, at host: NWEndpoint.Host) async throws -> NWListener {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: host, port: try #require(NWEndpoint.Port(rawValue: port)))
    let listener = try NWListener(using: parameters)
    listener.newConnectionHandler = { $0.cancel() }
    let states = AsyncStream<Bool> { found in
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: found.yield(true)
            case .failed, .waiting, .cancelled: found.yield(false)
            default: break
            }
        }
    }
    listener.start(queue: .global())
    var isReady = false
    for await state in states {
        isReady = state
        break
    }
    guard isReady else {
        listener.cancel()
        throw POSIXError(.EADDRINUSE)
    }
    return listener
}

enum Holder {
    case allIPv4, allIPv6, both
}

/// Another app that listens on all addresses, as generous as the system lets it be. Returns its socket.
func hold(_ port: UInt16, on holder: Holder) throws -> Int32 {
    func check(_ result: Int32) throws -> Int32 {
        guard result >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL) }
        return result
    }
    let descriptor = try check(socket(holder == .allIPv4 ? AF_INET : AF_INET6, SOCK_STREAM, 0))
    var (yes, isOnlyIPv6): (Int32, Int32) = (1, holder == .both ? 0 : 1)
    let size = socklen_t(MemoryLayout<Int32>.size)
    for option in [SO_REUSEADDR, SO_REUSEPORT] { _ = try check(setsockopt(descriptor, SOL_SOCKET, option, &yes, size)) }
    if holder == .allIPv4 {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        _ = try check(withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        })
    } else {
        _ = try check(setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &isOnlyIPv6, size))
        var address = sockaddr_in6()
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        _ = try check(withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        })
    }
    _ = try check(listen(descriptor, 8))
    return descriptor
}

func isFree(_ port: UInt16) async -> Bool {
    guard let listener = try? await listen(on: port, at: .ipv4(.loopback)) else { return false }
    listener.cancel()
    return true
}

func becomesFree(_ port: UInt16) async -> Bool {
    for host in [NWEndpoint.Host.ipv4(.loopback), .ipv6(.loopback)] {
        guard let listener = try? await occupy(port, at: host) else { return false }
        listener.cancel()
    }
    return true
}

/// Waits until the connection stands.
func send(_ text: String, on socket: LoopbackSocket) async {
    for _ in 0..<200 {
        if (try? socket.send(Data(text.utf8))) == true { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// Opens a connection and says nothing.
func silentConnection(to port: UInt16, at host: NWEndpoint.Host = "127.0.0.1") async -> NWConnection {
    let connection = NWConnection(host: host, port: NWEndpoint.Port(rawValue: port) ?? 1, using: .tcp)
    let (changes, change) = AsyncStream.makeStream(of: Void.self)
    connection.stateUpdateHandler = { state in
        switch state {
        case .ready, .waiting, .failed, .cancelled: change.finish()
        default: break
        }
    }
    connection.start(queue: .global())
    for await _ in changes {}
    return connection
}

/// Two ports of its own for every test, they run side by side.
private let nextPort = Mutex<UInt16>(UInt16.random(in: 20000..<40000))
func testPorts() -> [UInt16] {
    nextPort.withLock { port in
        defer { port += 2 }
        return [port, port + 1]
    }
}

nonisolated final class FakeNotifications: Notifying, @unchecked Sendable {
    private let lock = NSLock()
    private var isAllowed = true
    private var asked = 0
    private var pending: [UNNotificationRequest] = []

    var questions: Int { lock.withLock { asked } }
    var requests: [UNNotificationRequest] { lock.withLock { pending } }
    func refuse() { lock.withLock { isAllowed = false } }

    func askForPermission() async -> Bool {
        lock.withLock {
            asked += 1
            return isAllowed
        }
    }

    func add(_ request: UNNotificationRequest) async throws {
        lock.withLock {
            pending.removeAll { $0.identifier == request.identifier }
            pending.append(request)
        }
    }

    func pending() async -> [String] { requests.map(\.identifier) }

    func remove(_ identifiers: [String]) { lock.withLock { pending.removeAll { identifiers.contains($0.identifier) } } }
}

/// An app, a server and the way from one to the other.
final class ConnectScene {
    let app: TestApp
    let server = FakeServer()
    let sheet = FakeSheet()
    let notifications = FakeNotifications()
    let ports = testPorts()
    let address: ServerAddress
    var hasPasscode = true
    var timeout = Duration.seconds(20)
    var lockLimit = Duration.seconds(300)
    private(set) var certificateLooks = 0
    let certificateGate = Gate()
    private(set) var clipboardClears = 0

    init(_ address: String = "nas.local", servers: [ServerRecord] = [], signedOut: [ServerRecord] = []) throws {
        self.address = try ServerAddress(parsing: address)
        app = try TestApp(servers, signedOut: signedOut)
    }

    var pins: CertificatePins { CertificatePins(keychain: app.keychain) }
    var saved: StoredLogin? { app.credentials.login(for: address) }

    var tools: ConnectTools {
        let expiry = TokenExpiry(notifications: notifications)
        return ConnectTools(
            credentials: LoginsWithReminders(logins: app.credentials, expiry: expiry),
            pins: pins,
            transport: { [server] in server.transport(for: $0, pin: $1) },
            certificate: { [unowned self] _ in
                certificateLooks += 1
                await certificateGate.pass()
                return testCertificate
            },
            hasPasscode: { [unowned self] in hasPasscode },
            sheet: sheet,
            ports: ports,
            loginTimeout: timeout,
            lockLimit: lockLimit,
            expiry: expiry,
            clearClipboard: { [unowned self] in clipboardClears += 1 }
        )
    }

    func connect(to known: ServerRecord? = nil) -> ConnectModel {
        let model = ConnectModel(app: app.model, tools: tools, server: known)
        if known == nil { model.addressText = address.origin }
        return model
    }

    /// Up to the token field.
    func connectToTokenStep(to known: ServerRecord? = nil) async -> ConnectModel {
        let model = connect(to: known)
        await model.checkAddress()
        model.chooseToken()
        #expect(model.step == .token)
        return model
    }

    func connectToBrowserStep(to known: ServerRecord? = nil) async -> ConnectModel {
        server.offerBrowserLogin(at: address.origin)
        let model = connect(to: known)
        await model.checkAddress()
        #expect(model.step == .method(browserAvailable: true))
        model.chooseBrowser()
        return model
    }
}
