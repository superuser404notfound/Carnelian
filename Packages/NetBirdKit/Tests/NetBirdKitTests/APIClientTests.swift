import Foundation
@testable import NetBirdKit
import Synchronization
import Testing

private actor RecordingTransport: HTTPTransport {
    enum Answer {
        case status(Int, String)
        case failure(any Error)
    }

    private(set) var requests: [URLRequest] = []
    private let answer: Answer

    init(_ answer: Answer) {
        self.answer = answer
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        switch answer {
        case .status(let status, let body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(body.utf8), response)
        case .failure(let error):
            throw error
        }
    }
}

private func client(
    _ transport: RecordingTransport,
    credential: any CredentialProviding = Credential.token("abc"),
    isReadOnly: Bool = false
) throws -> APIClient {
    APIClient(
        address: try ServerAddress(parsing: "nb.example.com:8443"),
        credential: credential,
        isReadOnly: isReadOnly,
        transport: transport
    )
}

private func failure(_ body: () async throws(APIError) -> JSONValue) async -> APIError? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error
    }
}

private let methods: [WriteMethod] = [.post, .put, .delete]

// MARK: - Requests

@Test func tokenHeader() async throws {
    let transport = RecordingTransport(.status(200, "[]"))
    let answer = try await client(transport).get("/api/peers")

    let request = try #require(await transport.requests.first)
    #expect(answer == .array([]))
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Token abc")
    #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
    // This test runs outside of an app, so there is no version. `UserAgentTests` of the app requires one.
    #expect(request.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Carnelian") == true)
    #expect(APIClient.userAgent(version: "1.2") == "Carnelian/1.2")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == nil)
    #expect(request.url?.absoluteString == "https://nb.example.com:8443/api/peers")
    #expect(request.httpMethod == "GET")
    #expect(request.httpBody == nil)
    #expect(request.timeoutInterval == 20)
}

// MARK: - Deadline

/// Moves only when a test says so.
private final class TestClock: Sendable {
    private let state = Mutex(ContinuousClock.now)
    var deadline: WriteDeadline { WriteDeadline(state.withLock { $0 } + .seconds(45)) { [self] in state.withLock { $0 } } }
    func wait(_ duration: Duration) { state.withLock { $0 += duration } }
}

@Test func nothingIsSentPastTheDeadline() async throws {
    let clock = TestClock()
    let transport = RecordingTransport(.status(200, "{}"))
    let plain = try client(transport)
    let limited = plain.limited(by: clock.deadline)
    clock.wait(.seconds(44))
    _ = try await limited.write(.put, "/api/peers/p1", body: .object([:]))
    #expect(await transport.requests.count == 1)

    clock.wait(.seconds(1))
    for method in methods {
        #expect(await failure { () async throws(APIError) in try await limited.write(method, "/api/peers/p1", body: nil) } == .deadlinePassed)
    }
    #expect(await failure { () async throws(APIError) in try await limited.get("/api/peers/p1") } == .deadlinePassed)
    #expect(await transport.requests.count == 1)
    // The reads of the screens do not belong to the change.
    _ = try await plain.get("/api/peers")
    #expect(await transport.requests.count == 2)
}

@Test func theDeadlineIsLookedAtAgainAfterWaitingForTheLogin() async throws {
    struct Slow: CredentialProviding {
        let clock: TestClock
        func credential() async throws(APIError) -> Credential {
            clock.wait(.seconds(60))
            return .token("abc")
        }
    }
    let clock = TestClock()
    let transport = RecordingTransport(.status(200, "{}"))
    let limited = try client(transport, credential: Slow(clock: clock)).limited(by: clock.deadline)
    #expect(await failure { () async throws(APIError) in try await limited.write(.delete, "/api/peers/p1", body: nil) } == .deadlinePassed)
    #expect(await transport.requests.isEmpty)
}

@Test func bearerHeader() async throws {
    let transport = RecordingTransport(.status(200, "[]"))
    _ = try await client(transport, credential: Credential.bearer("abc")).get("/api/peers")

    #expect(await transport.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer abc")
}

@Test(arguments: [(WriteMethod.post, "POST"), (.put, "PUT"), (.delete, "DELETE")])
func writeSendsMethodAndBody(_ method: WriteMethod, _ name: String) async throws {
    let transport = RecordingTransport(.status(200, #"{"id":"g1"}"#))
    let body = JSONValue.object(["name": .string("lab")])
    let answer = try await client(transport).write(method, "/api/groups", body: body)

    let request = try #require(await transport.requests.first)
    #expect(answer == .object(["id": .string("g1")]))
    #expect(request.httpMethod == name)
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(try JSONDecoder().decode(JSONValue.self, from: try #require(request.httpBody)) == body)
}

@Test func queryStaysAQuery() async throws {
    let transport = RecordingTransport(.status(200, "[]"))
    _ = try await client(transport).get("/api/peers?name=lab")

    #expect(await transport.requests.first?.url?.query() == "name=lab")
}

private actor Refreshing: CredentialProviding {
    private var count = 0

    func credential() async throws(APIError) -> Credential {
        count += 1
        return .bearer("t\(count)")
    }
}

@Test func credentialIsAskedOncePerRequest() async throws {
    let transport = RecordingTransport(.status(200, "[]"))
    let api = try client(transport, credential: Refreshing())
    _ = try await api.get("/api/peers")
    _ = try await api.get("/api/peers")

    let sent = await transport.requests.map { $0.value(forHTTPHeaderField: "Authorization") }
    #expect(sent == ["Bearer t1", "Bearer t2"])
}

private struct Expired: CredentialProviding {
    func credential() async throws(APIError) -> Credential {
        throw .unauthorized
    }
}

@Test func failingCredentialSendsNothing() async throws {
    let transport = RecordingTransport(.status(200, "[]"))
    let api = try client(transport, credential: Expired())

    #expect(await failure { () throws(APIError) in try await api.get("/api/peers") } == .unauthorized)
    #expect(await failure { () throws(APIError) in try await api.write(.delete, "/api/peers/p1", body: nil) } == .unauthorized)
    #expect(await transport.requests.isEmpty)
}

/// Waits until its task is cancelled, and still hands out the token.
private struct Slow: CredentialProviding {
    func credential() async throws(APIError) -> Credential {
        while !Task.isCancelled { await Task.yield() }
        return .token("abc")
    }
}

/// A read that only gets its turn after the session has ended must not send the token any more.
@Test(arguments: [true, false]) func aCancelledReadSendsNothing(_ isSlow: Bool) async throws {
    let transport = RecordingTransport(.status(200, "[]"))
    let api = try client(transport, credential: isSlow ? Slow() : Credential.token("abc"))
    let read = Task { await failure { () throws(APIError) in try await api.get("/api/peers") } }
    read.cancel()

    #expect(await read.value == .unreachable)
    #expect(await transport.requests.isEmpty)
}

@Test(arguments: methods)
func readOnlySendsNothing(_ method: WriteMethod) async throws {
    let transport = RecordingTransport(.status(200, "{}"))
    let api = try client(transport, isReadOnly: true)

    #expect(await failure { () throws(APIError) in try await api.write(method, "/api/peers/p1", body: nil) } == .readOnly)
    #expect(await transport.requests.isEmpty)
}

@Test func readOnlyStillReads() async throws {
    let transport = RecordingTransport(.status(200, "[]"))
    _ = try await client(transport, isReadOnly: true).get("/api/peers")

    #expect(await transport.requests.count == 1)
}

/// Whoever holds the client already must not keep the right to write.
@Test func readOnlyCanBeSwitchedWhileTheClientLives() async throws {
    let transport = RecordingTransport(.status(200, "{}"))
    let isOn = Mutex(false)
    let api = APIClient(
        address: try ServerAddress(parsing: "nb.example.com"), credential: Credential.token("abc"),
        isReadOnly: isOn.withLock { $0 }, transport: transport
    )
    let copy = api
    #expect(await failure { () throws(APIError) in try await copy.write(.put, "/api/peers/p1", body: nil) } == nil)
    isOn.withLock { $0 = true }
    #expect(await failure { () throws(APIError) in try await copy.write(.put, "/api/peers/p1", body: nil) } == .readOnly)
    #expect(await transport.requests.count == 1)
    isOn.withLock { $0 = false }
    #expect(await failure { () throws(APIError) in try await copy.write(.put, "/api/peers/p1", body: nil) } == nil)
}

// MARK: - Paths

@Test(arguments: [
    ("d0qk1abc-DEF_~", "d0qk1abc-DEF_~"),
    ("a/b", "a%2Fb"),
    ("a?b=1", "a%3Fb%3D1"),
    ("a#b", "a%23b"),
    ("..", "%2E%2E"),
    ("50%", "50%25"),
    ("a b", "a%20b"),
    ("ü", "%C3%BC"),
])
func pathComponentIsEncoded(_ id: String, _ encoded: String) {
    #expect(APIClient.pathComponent(id) == encoded)
}

@Test(arguments: ["a?b", "a#b", "50%", "a%2Fb", "a b", "ü"])
func strangeIDStaysOnePathComponent(_ id: String) async throws {
    // "a%2Fb" is an ID that only looks encoded. It has no slash of its own.
    let transport = RecordingTransport(.status(200, "{}"))
    let path = "/api/peers/" + APIClient.pathComponent(id)
    _ = try await client(transport).get(path)

    let url = try #require(await transport.requests.first?.url)
    #expect(url.absoluteString == "https://nb.example.com:8443" + path)
    #expect(url.query() == nil)
    #expect(url.fragment() == nil)
}

// Encoding is not enough for these: the server decodes before it routes, so they would still move.
@Test(arguments: ["", ".", "..", "a/b", "../users", "x/../../users"])
func idThatWouldChangeTheEndpointIsNotSent(_ id: String) async throws {
    let transport = RecordingTransport(.status(200, "{}"))
    let api = try client(transport)
    let path = "/api/peers/" + APIClient.pathComponent(id)

    #expect(await failure { () throws(APIError) in try await api.get(path) } == .unexpectedResponse)
    #expect(await failure { () throws(APIError) in try await api.write(.delete, path, body: nil) } == .unexpectedResponse)
    #expect(await transport.requests.isEmpty)
}

@Test(arguments: [
    "/oauth2/token", "api/peers", "@evil.example/api/", "/api/../oauth2", "/api/peers/%2e%2e/users",
    "/api/peers/p1#x", "/api/peers/a b", "/api/peers/%zz",
])
func pathOutsideTheAPIIsNotSent(_ path: String) async throws {
    let transport = RecordingTransport(.status(200, "{}"))
    let api = try client(transport)

    #expect(await failure { () throws(APIError) in try await api.get(path) } == .unexpectedResponse)
    #expect(await transport.requests.isEmpty)
}

// MARK: - Answers

@Test func htmlIsUnexpected() async throws {
    let api = try client(RecordingTransport(.status(200, "<html>")))

    #expect(await failure { () throws(APIError) in try await api.get("/api/peers") } == .unexpectedResponse)
}

@Test func emptyBodyOnGetIsUnexpected() async throws {
    let api = try client(RecordingTransport(.status(200, "")))

    #expect(await failure { () throws(APIError) in try await api.get("/api/peers") } == .unexpectedResponse)
}

@Test(arguments: methods)
func emptyBodyOnWriteIsFine(_ method: WriteMethod) async throws {
    let api = try client(RecordingTransport(.status(200, "")))

    #expect(try await api.write(method, "/api/peers/p1", body: nil) == .null)
}

@Test(arguments: methods)
func unreadableSuccessOnWriteIsUnknown(_ method: WriteMethod) async throws {
    let api = try client(RecordingTransport(.status(200, "<html>")))

    #expect(await failure { () throws(APIError) in try await api.write(method, "/api/peers/p1", body: nil) } == .outcomeUnknown)
}

@Test func serverMessageIsKept() async throws {
    let api = try client(RecordingTransport(.status(422, #"{"message":"group name shouldn't be empty","code":422}"#)))

    #expect(await failure { () throws(APIError) in try await api.write(.post, "/api/groups", body: nil) }
        == .rejected(message: "group name shouldn't be empty"))
}

@Test(arguments: ["", "<html>", #"{"code":400}"#, #"{"message":7}"#])
func unreadableRejectionHasNoMessage(_ body: String) async throws {
    let api = try client(RecordingTransport(.status(400, body)))

    #expect(await failure { () throws(APIError) in try await api.get("/api/peers") } == .rejected(message: ""))
}

@Test func longServerMessageIsCut() async throws {
    let long = String(repeating: "x", count: 600)
    let api = try client(RecordingTransport(.status(409, #"{"message":"\#(long)"}"#)))

    #expect(await failure { () throws(APIError) in try await api.get("/api/peers") }
        == .rejected(message: String(repeating: "x", count: 500)))
}

@Test(arguments: [
    (302, APIError.redirectRefused),
    (401, .unauthorized),
    (403, .forbidden),
    (404, .notFound),
    (405, .unsupportedByServer),
    (500, .serverFailure(status: 500)),
    (501, .unsupportedByServer),
    (502, .serverFailure(status: 502)),
    (503, .serverFailure(status: 503)),
    (504, .serverFailure(status: 504)),
    (520, .serverFailure(status: 520)),
    (524, .serverFailure(status: 524)),
])
func statusMapping(_ status: Int, _ expected: APIError) async throws {
    let api = try client(RecordingTransport(.status(status, "")))

    #expect(await failure { () throws(APIError) in try await api.get("/api/peers") } == expected)
}

/// NetBird 0.86.0 says this for a deleted or unknown token, on every path.
@Test(arguments: [
    (#"{"message":"invalid token: pat: 0a1b2c not found","code":404}"#, APIError.unauthorized),
    (#"{"message":"peer not found: invalid token","code":404}"#, .notFound),
    (#"{"message":"peer not found: x","code":404}"#, .notFound),
    (#"{"code":404}"#, .notFound),
    ("not JSON", .notFound),
])
func aRevokedTokenIsARefusedLogin(_ body: String, _ expected: APIError) async throws {
    let api = try client(RecordingTransport(.status(404, body)))

    #expect(await failure { () throws(APIError) in try await api.get("/api/peers/p1") } == expected)
    for method in methods {
        #expect(await failure { () throws(APIError) in try await api.write(method, "/api/peers/p1", body: nil) } == expected)
    }
}

@Test(arguments: [
    (302, APIError.redirectRefused),
    (401, .unauthorized),
    (403, .forbidden),
    (404, .notFound),
    (405, .unsupportedByServer),
    (500, .serverFailure(status: 500)),
    (501, .unsupportedByServer),
    (502, .outcomeUnknown),
    (503, .outcomeUnknown),
    (504, .outcomeUnknown),
    (520, .outcomeUnknown),
    (521, .outcomeUnknown),
    (522, .outcomeUnknown),
    (523, .outcomeUnknown),
    (524, .outcomeUnknown),
    (525, .serverFailure(status: 525)),
])
func statusMappingOnWrite(_ status: Int, _ expected: APIError) async throws {
    let transport = RecordingTransport(.status(status, ""))
    let api = try client(transport)

    #expect(await failure { () throws(APIError) in try await api.write(.put, "/api/peers/p1", body: nil) } == expected)
    #expect(await transport.requests.count == 1)
}

// MARK: - Transport errors

@Test(arguments: [URLError.Code.timedOut, .networkConnectionLost, .cannotConnectToHost, .cancelled, .badServerResponse])
func failedGetIsUnreachable(_ code: URLError.Code) async throws {
    let transport = RecordingTransport(.failure(URLError(code)))
    let api = try client(transport)

    #expect(await failure { () throws(APIError) in try await api.get("/api/peers") } == .unreachable)
    #expect(await transport.requests.count == 1)
}

@Test(arguments: [URLError.Code.timedOut, .networkConnectionLost, .cancelled, .badServerResponse, .unknown])
func lostWriteIsUnknown(_ code: URLError.Code) async throws {
    let transport = RecordingTransport(.failure(URLError(code)))
    let api = try client(transport)

    #expect(await failure { () throws(APIError) in try await api.write(.post, "/api/groups", body: nil) } == .outcomeUnknown)
    #expect(await transport.requests.count == 1)
}

@Test(arguments: [
    URLError.Code.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
    .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
    .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
    .clientCertificateRejected, .clientCertificateRequired,
])
func writeThatNeverArrivedIsUnreachable(_ code: URLError.Code) async throws {
    let transport = RecordingTransport(.failure(URLError(code)))
    let api = try client(transport)

    #expect(await failure { () throws(APIError) in try await api.write(.delete, "/api/peers/p1", body: nil) } == .unreachable)
    #expect(await transport.requests.count == 1)
}

@Test func otherErrorsCountAsLost() async throws {
    let api = try client(RecordingTransport(.failure(CancellationError())))

    #expect(await failure { () throws(APIError) in try await api.get("/api/peers") } == .unreachable)
    #expect(await failure { () throws(APIError) in try await api.write(.put, "/api/peers/p1", body: nil) } == .outcomeUnknown)
}

@Test(arguments: [APIError.certificateRejected, .certificateChanged(old: "aa", new: "bb"), .redirectRefused])
func transportsOwnErrorIsPassedOn(_ error: APIError) async throws {
    let api = try client(RecordingTransport(.failure(error)))

    #expect(await failure { () throws(APIError) in try await api.get("/api/peers") } == error)
    #expect(await failure { () throws(APIError) in try await api.write(.put, "/api/peers/p1", body: nil) } == error)
}

// MARK: - Secrets

private func everyPrint(of value: Any) -> String {
    var dumped = ""
    dump(value, to: &dumped)
    return [String(describing: value), String(reflecting: value), "\(value)", dumped].joined(separator: "\n")
}

@Test(arguments: [Credential.token("s3cret"), .bearer("s3cret")])
func credentialNeverPrints(_ credential: Credential) {
    #expect("\(credential)" == "Credential(hidden)")
    #expect(!everyPrint(of: credential).contains("s3cret"))
    #expect(!everyPrint(of: [credential as any CredentialProviding]).contains("s3cret"))
    #expect(Mirror(reflecting: credential).children.isEmpty)
}

// A provider written later may not hide its token, so the client must not show the provider.
private struct Careless: CredentialProviding {
    let secret = "s3cret"

    func credential() async throws(APIError) -> Credential {
        .token(secret)
    }
}

@Test func clientNeverPrintsItsProvider() throws {
    let api = try client(RecordingTransport(.status(200, "[]")), credential: Careless())

    #expect(!everyPrint(of: api).contains("s3cret"))
    #expect(!everyPrint(of: [api]).contains("s3cret"))
}

@Test func clientNeverPrintsItsServer() throws {
    let api = try client(RecordingTransport(.status(200, "[]")), isReadOnly: true)

    #expect(!everyPrint(of: api).contains("example"))
    #expect(!everyPrint(of: api).contains("8443"))
}

// MARK: - Main thread

@MainActor @Test func largeAnswerDoesNotBlockTheMainActor() async throws {
    let peer = #"{"id":"d0qk1abc","name":"lab","ip":"100.64.0.1","connected":true,"groups":[{"id":"g1","peers_count":2}]}"#
    let body = "[" + Array(repeating: peer, count: 20_000).joined(separator: ",") + "]"
    let clock = ContinuousClock()
    let decoding = try clock.measure { _ = try JSONDecoder().decode(JSONValue.self, from: Data(body.utf8)) }

    let api = try client(RecordingTransport(.status(200, body)))
    var isDone = false
    let load = Task {
        defer { isDone = true }
        return try await api.get("/api/peers")
    }
    var longestGap = Duration.zero
    var last = clock.now
    while !isDone {
        await Task.yield()
        longestGap = max(longestGap, last.duration(to: clock.now))
        last = clock.now
    }
    guard case .array(let peers) = try await load.value else { Issue.record("No list"); return }
    #expect(peers.count == 20_000)
    #expect(longestGap < decoding / 2)
}
