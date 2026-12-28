#if os(macOS)
import dnssd
import Foundation
@testable import NetBirdKit
import Network
import Testing

/// Made once, a key pair per test would only cost time.
private enum Certificates {
    static let first = Result { try TestCertificate(name: "IP:127.0.0.1,DNS:localhost") }
    static let second = Result { try TestCertificate(name: "IP:127.0.0.1,DNS:localhost") }
    static let otherName = Result { try TestCertificate(name: "DNS:other.example.com") }
    static let expired = Result { try TestCertificate(name: "IP:127.0.0.1", expired: true) }
}

private func address(_ server: TLSTestServer, host: String = "127.0.0.1") throws -> ServerAddress {
    try ServerAddress(parsing: "\(host):\(server.port)")
}

private func transport(_ server: TLSTestServer, pin: TestCertificate?) throws -> URLSessionTransport {
    URLSessionTransport(address: try address(server), pinnedFingerprint: pin?.fingerprint)
}

private func client(port: UInt16, pin: TestCertificate?) throws -> APIClient {
    let address = try ServerAddress(parsing: "127.0.0.1:\(port)")
    return APIClient(
        address: address, credential: Credential.token("s3cret"), isReadOnly: false,
        transport: URLSessionTransport(address: address, pinnedFingerprint: pin?.fingerprint)
    )
}

private func request(_ server: TLSTestServer, _ path: String = "/api/peers", method: String = "GET", body: String? = nil) throws -> URLRequest {
    var request = URLRequest(url: try address(server).url(path: path), timeoutInterval: 5)
    request.httpMethod = method
    request.httpBody = body.map { Data($0.utf8) }
    request.setValue("Token s3cret", forHTTPHeaderField: "Authorization")
    return request
}

private func failure(_ body: () async throws -> Any) async -> (any Error)? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error
    }
}

private func refusal(_ body: () async throws -> Any) async -> APIError? {
    await failure(body) as? APIError
}

@Suite(.timeLimit(.minutes(1)))
struct TransportTests {
    // MARK: - Redirects

    @Test func redirectToOtherOriginIsRefused() async throws {
        let certificate = try Certificates.first.get()
        let second = try await TLSTestServer(certificate)
        let target = "https://localhost:\(second.port)/api/peers"
        let first = try await TLSTestServer(certificate) { _ in .http(302, ["Location": target]) }
        let transport = try transport(first, pin: certificate)

        #expect(await refusal { try await transport.send(try request(first)) } == .redirectRefused)
        #expect(first.requests.count == 1)
        #expect(second.requests.isEmpty)
        #expect(second.receivedBytes == 0)
    }

    @Test func redirectToOtherPortIsRefused() async throws {
        let certificate = try Certificates.first.get()
        let second = try await TLSTestServer(certificate)
        let target = "https://127.0.0.1:\(second.port)/api/peers"
        let first = try await TLSTestServer(certificate) { _ in .http(307, ["Location": target]) }
        let transport = try transport(first, pin: certificate)

        #expect(await refusal { try await transport.send(try request(first)) } == .redirectRefused)
        #expect(second.requests.isEmpty)
        #expect(second.receivedBytes == 0)
    }

    // The same server under another name, without encryption, with a login in the link, and by a relative link.
    @Test(arguments: [
        "https://localhost:PORT/api/users", "http://127.0.0.1:PORT/api/users", "https://a:b@127.0.0.1:PORT/api/users",
        "//localhost:PORT/api/users", "https://127.0.0.1/api/users", "https://127.0.0.1.example.com:PORT/api/users",
        // The final dot switches the search domains off, so this name can lead to another machine.
        "https://127.0.0.1.:PORT/api/users",
    ])
    func redirectAwayFromTheAddressIsRefused(_ location: String) async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate) { request in
            let port = request.headers["host"]!.split(separator: ":").last!
            return .http(302, ["Location": location.replacing("PORT", with: port)])
        }
        let transport = try transport(server, pin: certificate)

        #expect(await refusal { try await transport.send(try request(server)) } == .redirectRefused)
        #expect(server.requests.count == 1)
    }

    @Test(arguments: [301, 302, 303, 307, 308])
    func redirectInsideTheOriginKeepsTheLogin(_ status: Int) async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate) { request in
            request.path == "/api/peers" ? .http(status, ["Location": "/api/peers/"]) : .http(200, body: "[7]")
        }
        let (data, response) = try await transport(server, pin: certificate).send(try request(server))

        #expect(response.statusCode == 200)
        #expect(data == Data("[7]".utf8))
        #expect(server.requests.map(\.path) == ["/api/peers", "/api/peers/"])
        #expect(server.requests.map { $0.headers["authorization"] } == ["Token s3cret", "Token s3cret"])
    }

    @Test func secondRedirectIsCheckedToo() async throws {
        let certificate = try Certificates.first.get()
        let second = try await TLSTestServer(certificate)
        let target = "https://127.0.0.1:\(second.port)/api/peers"
        let first = try await TLSTestServer(certificate) { request in
            .http(302, ["Location": request.path == "/api/peers" ? "/api/peers/" : target])
        }
        let transport = try transport(first, pin: certificate)

        #expect(await refusal { try await transport.send(try request(first)) } == .redirectRefused)
        #expect(first.requests.count == 2)
        #expect(second.receivedBytes == 0)
    }

    @Test(arguments: ["POST", "PUT", "DELETE"], [302, 303, 307, 308])
    func writeIsNeverRedirected(_ method: String, _ status: Int) async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate) { _ in .http(status, ["Location": "/api/groups/"]) }
        let transport = try transport(server, pin: certificate)

        #expect(await refusal { try await transport.send(try request(server, method: method)) } == .redirectRefused)
        #expect(server.requests.count == 1)
    }

    @Test func requestForAnotherServerIsNotSent() async throws {
        let certificate = try Certificates.first.get()
        let mine = try await TLSTestServer(certificate)
        let other = try await TLSTestServer(certificate)
        let transport = try transport(mine, pin: certificate)

        #expect(await refusal { try await transport.send(try request(other)) } == .unexpectedResponse)
        #expect(other.receivedBytes == 0)
    }

    // MARK: - Certificates

    @Test func selfSignedWithoutPinIsRejected() async throws {
        let server = try await TLSTestServer(try Certificates.first.get())
        let transport = try transport(server, pin: nil)

        #expect(await refusal { try await transport.send(try request(server)) } == .certificateRejected)
        #expect(server.requests.isEmpty)
        #expect(server.receivedBytes == 0)
    }

    @Test func pinnedCertificateWorks() async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate) { _ in .http(200, body: "[1]") }
        let (data, response) = try await transport(server, pin: certificate).send(try request(server))

        #expect(response.statusCode == 200)
        #expect(data == Data("[1]".utf8))
        #expect(server.requests.first?.headers["authorization"] == "Token s3cret")
    }

    @Test func pinIsAcceptedInEverySpelling() async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate)
        let plain = certificate.fingerprint.replacing(":", with: "").lowercased()
        let transport = URLSessionTransport(address: try address(server), pinnedFingerprint: plain)

        #expect(try await transport.send(try request(server)).1.statusCode == 200)
    }

    @Test func changedCertificateStops() async throws {
        let old = try Certificates.first.get()
        let new = try Certificates.second.get()
        let server = try await TLSTestServer(new)
        let transport = try transport(server, pin: old)

        #expect(await refusal { try await transport.send(try request(server)) }
            == .certificateChanged(old: old.fingerprint, new: new.fingerprint))
        #expect(server.requests.isEmpty)
        #expect(server.receivedBytes == 0)
    }

    @Test func pinnedCertificateMayHaveAnotherNameOrBeExpired() async throws {
        for certificate in [try Certificates.otherName.get(), try Certificates.expired.get()] {
            let server = try await TLSTestServer(certificate)
            #expect(try await transport(server, pin: certificate).send(try request(server)).1.statusCode == 200)
        }
    }

    // The trusted half needs a trusted root. The check against the test server covers it on the simulator.
    @Test func onlyThePinnedCertificatePasses() {
        #expect(certificateVerdict(isSystemTrusted: true, presented: "aa", pinned: nil) == .systemTrusted)
        #expect(certificateVerdict(isSystemTrusted: true, presented: "aa", pinned: "bb")
            == .refused(.certificateChanged(old: "BB", new: "AA")))
        #expect(certificateVerdict(isSystemTrusted: false, presented: "aa", pinned: "AA") == .pinned)
        #expect(certificateVerdict(isSystemTrusted: false, presented: "aa", pinned: nil) == .refused(.certificateRejected))
        #expect(certificateVerdict(isSystemTrusted: false, presented: "aa", pinned: "bb")
            == .refused(.certificateChanged(old: "BB", new: "AA")))
        // Refused as well, but without a certificate there is nothing to say about one.
        #expect(certificateVerdict(isSystemTrusted: false, presented: nil, pinned: "bb") == .refused(.unreachable))
        #expect(certificateVerdict(isSystemTrusted: false, presented: nil, pinned: nil) == .refused(.unreachable))
    }

    // The evaluation can ask the issuer over the network, unencrypted.
    @Test func aPinnedServerIsNeverCheckedByTheSystem() {
        var checks = 0
        func isTrusted() -> Bool {
            checks += 1
            return true
        }
        _ = certificateVerdict(isSystemTrusted: isTrusted(), presented: "aa", pinned: "AA")
        _ = certificateVerdict(isSystemTrusted: isTrusted(), presented: "aa", pinned: "bb")
        _ = certificateVerdict(isSystemTrusted: isTrusted(), presented: nil, pinned: "bb")
        #expect(checks == 0)
        _ = certificateVerdict(isSystemTrusted: isTrusted(), presented: "aa", pinned: nil)
        #expect(checks == 1)
    }

    @Test func requestsAtTheSameTimeAllLearnTheReason() async throws {
        let old = try Certificates.first.get()
        let new = try Certificates.second.get()
        let server = try await TLSTestServer(new)
        let transport = try transport(server, pin: old)
        let request = try request(server)

        let errors = await withTaskGroup(of: APIError?.self) { group in
            for _ in 0..<12 { group.addTask { await refusal { try await transport.send(request) } } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(errors == Array(repeating: .certificateChanged(old: old.fingerprint, new: new.fingerprint), count: 12))
        #expect(server.receivedBytes == 0)
    }

    // TLS can resume an earlier session without showing the certificate again.
    @Test func earlierApprovalDoesNotOpenTheDoorForAnotherTransport() async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate)
        for _ in 0..<3 { _ = try await transport(server, pin: certificate).send(try request(server)) }
        let before = server.requests.count

        let unpinned = try transport(server, pin: nil)
        let wrong = try transport(server, pin: try Certificates.second.get())
        #expect(await refusal { try await unpinned.send(try request(server)) } == .certificateRejected)
        #expect(await refusal { try await wrong.send(try request(server)) }
            == .certificateChanged(old: try Certificates.second.get().fingerprint, new: certificate.fingerprint))
        #expect(server.requests.count == before)
    }

    @Test func certificateSwappedWhileTheTransportLives() async throws {
        let old = try Certificates.first.get()
        let new = try Certificates.second.get()
        let first = try await TLSTestServer(old) { _ in .http(200, ["Connection": "close"]) }
        let port = first.port
        let transport = try transport(first, pin: old)
        let request = try request(first)
        _ = try await transport.send(request)
        await first.stop()

        let second = try await TLSTestServer(new, port: port)
        #expect(await refusal { try await transport.send(request) }
            == .certificateChanged(old: old.fingerprint, new: new.fingerprint))
        #expect(second.receivedBytes == 0)
    }

    // MARK: - Nothing stored, nothing answered

    @Test func nothingIsStored() async throws {
        let configuration = URLSessionTransport.configuration()
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)

        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate) { _ in
            .http(200, ["Set-Cookie": "a=b; Path=/", "Cache-Control": "max-age=3600"])
        }
        let transport = try transport(server, pin: certificate)
        for _ in 0..<2 { _ = try await transport.send(try request(server)) }
        #expect(server.requests.count == 2)
        #expect(server.requests.allSatisfy { $0.headers["cookie"] == nil })
    }

    @Test(arguments: ["Basic realm=\"a\"", "Digest realm=\"a\", nonce=\"b\", qop=\"auth\"", "Negotiate", "NTLM"])
    func passwordChallengeIsNotAnswered(_ challenge: String) async throws {
        for method in ["GET", "POST"] {
            let certificate = try Certificates.first.get()
            let server = try await TLSTestServer(certificate) { _ in .http(401, ["WWW-Authenticate": challenge]) }
            let transport = try transport(server, pin: certificate)

            #expect(await refusal { try await transport.send(try request(server, method: method)) } == .unauthorized)
            #expect(server.requests.map { $0.headers["authorization"] } == ["Token s3cret"])
        }
    }

    // With TLS 1.2 the server ends the handshake, so the write was certainly not sent.
    @Test(arguments: [(tls_protocol_version_t.TLSv12, APIError.unreachable), (.TLSv13, .outcomeUnknown)])
    func clientCertificateIsNeverShown(_ version: tls_protocol_version_t, _ write: APIError) async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate, asksForClientCertificate: true, newestTLS: version)
        let api = try client(port: server.port, pin: certificate)

        #expect(await refusal { try await api.get("/api/peers") } == .clientCertificateRequired)
        #expect(await refusal { try await api.write(.post, "/api/groups", body: .object([:])) } == write)
        #expect(server.clientCertificates == 0)
        #expect(server.requests.isEmpty)
    }

    // MARK: - Lost and cancelled

    @Test func callersCancellationIsNotACertificateProblem() async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate) { _ in .silence }
        let transport = try transport(server, pin: certificate)
        let request = try request(server)
        let task = Task { await failure { try await transport.send(request) } }
        while server.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()

        #expect((await task.value as? URLError)?.code == .cancelled)
    }

    // MARK: - Somebody without a key

    // Whoever sits in between can end a connection with bytes of his choice, and URLSession turns them into errors
    // about certificates. None of that may read like a word about the server's certificate or the login.

    @Test(arguments: [40, 42, 43, 44, 45, 46, 48, 49, 51, 116], [false, true])
    func alertInsteadOfACertificateSaysNothing(_ code: UInt8, _ isPinned: Bool) async throws {
        let pin = isPinned ? try Certificates.first.get() : nil
        let meddler = try await Meddler(inFrontOf: nil, fromMessage: 1, says: Meddler.alert(code))
        let api = try client(port: meddler.port, pin: pin)

        #expect(await refusal { try await api.get("/api/peers") } == .unreachable)
        #expect(await refusal { try await api.write(.post, "/api/groups", body: .object([:])) } == .unreachable)
    }

    enum Moment: CaseIterable {
        /// The certificate is accepted, the handshake is not over, nothing was sent.
        case oldHandshake
        case oldAfterRequest
        /// TLS 1.3 sends the request together with the end of the handshake.
        case newAfterRequest

        var version: tls_protocol_version_t { self == .newAfterRequest ? .TLSv13 : .TLSv12 }
        var message: Int { self == .oldAfterRequest ? 3 : 2 }
        /// What was sent may have been done.
        var write: APIError { self == .oldHandshake ? .unreachable : .outcomeUnknown }
    }

    @Test(arguments: Moment.allCases, [Meddler.junk, Meddler.alert(42), Meddler.alert(48), Meddler.alert(116)])
    func bytesAfterTheCertificateSayNothing(_ moment: Moment, _ bytes: Data) async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate, newestTLS: moment.version) { _ in .silence }

        let reading = try await Meddler(inFrontOf: server.port, fromMessage: moment.message, says: bytes)
        let read = try client(port: reading.port, pin: certificate)
        #expect(await refusal { try await read.get("/api/peers") } == .unreachable)

        let writing = try await Meddler(inFrontOf: server.port, fromMessage: moment.message, says: bytes)
        let write = try client(port: writing.port, pin: certificate)
        #expect(await refusal { try await write.write(.post, "/api/groups", body: .object([:])) } == moment.write)
        #expect(server.requests.filter { $0.method == "POST" }.count <= (moment == .oldHandshake ? 0 : 1))
    }

    // The first connection reaches the server and is asked for a client certificate. The next one never does.
    @Test(arguments: [(tls_protocol_version_t.TLSv12, 3), (.TLSv13, 2)], [UInt8(42), 48, 116])
    func questionFromAnEarlierConnectionDoesNotCount(_ setup: (tls_protocol_version_t, Int), _ code: UInt8) async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate, asksForClientCertificate: true, newestTLS: setup.0)
        let meddler = try await Meddler(inFrontOf: server.port, fromMessage: setup.1, says: Meddler.alert(code))
        let api = try client(port: meddler.port, pin: certificate)

        #expect(await refusal { try await api.get("/api/peers") } == .unreachable)
    }

    // MARK: - Lost writes

    // A kept connection the server just closed is where URLSession likes to try again on its own.
    @Test(arguments: ["POST", "PUT", "DELETE"], [false, true])
    func lostWriteIsNotSentAgain(_ method: String, _ onUsedConnection: Bool) async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate) { $0.method == "GET" ? .http(200) : .hangUp }
        let transport = try transport(server, pin: certificate)
        if onUsedConnection { _ = try await transport.send(try request(server)) }

        let body = method == "DELETE" ? nil : #"{"name":"lab"}"#
        let error = await failure { try await transport.send(try request(server, method: method, body: body)) }
        #expect(error is URLError)
        #expect(server.requests.filter { $0.method == method }.count == 1)
    }

    @Test func connectionsCloseWithTheTransport() async throws {
        let certificate = try Certificates.first.get()
        let server = try await TLSTestServer(certificate)
        weak var released: URLSessionTransport?
        do {
            let transport = try transport(server, pin: certificate)
            released = transport
            _ = try await transport.send(try request(server))
            #expect(server.closedConnections == 0)
        }
        #expect(released == nil)
        for _ in 0..<200 where server.closedConnections == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(server.closedConnections == 1)
    }

    // MARK: - Showing the certificate

    @Test func presentedCertificateSendsNothing() async throws {
        let certificate = try TestCertificate(name: "IP:127.0.0.1", subject: "/O=Lab/CN=nb.lan")
        let server = try await TLSTestServer(certificate)
        let summary = try await presentedCertificate(at: try address(server))

        #expect(summary.subject == "nb.lan")
        #expect(summary.issuer == "nb.lan")
        #expect(summary.sha256 == certificate.fingerprint)
        let days = try #require(summary.validUntil).timeIntervalSinceNow / 86_400
        #expect((89...90.1).contains(days))
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.receivedBytes == 0)
        #expect(server.requests.isEmpty)
    }

    @Test func presentedCertificateOfAClosedPortIsUnreachable() async throws {
        let server = try await TLSTestServer(try Certificates.first.get())
        let address = try address(server)
        await server.stop()

        #expect(await refusal { try await presentedCertificate(at: address) } == .unreachable)
    }

    @Test(arguments: [Meddler.alert(42), Meddler.alert(48), Meddler.alert(116), Meddler.junk])
    func presentedCertificateWithoutOneIsUnreachable(_ bytes: Data) async throws {
        let meddler = try await Meddler(inFrontOf: nil, fromMessage: 1, says: bytes)
        let address = try ServerAddress(parsing: "127.0.0.1:\(meddler.port)")
        let started = ContinuousClock.now

        #expect(await refusal { try await presentedCertificate(at: address) } == .unreachable)
        #expect(started.duration(to: .now) < .seconds(10))
    }

    @Test func presentedCertificateCanBeCancelled() async throws {
        // Takes the connection and never says a word.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (events, event) = AsyncStream.makeStream(of: UInt16?.self)
        listener.stateUpdateHandler = { [unowned listener] in if case .ready = $0 { event.yield(listener.port?.rawValue) } }
        listener.newConnectionHandler = { $0.start(queue: .global()); event.yield(nil) }
        listener.start(queue: .global())
        defer { listener.cancel() }
        var iterator = events.makeAsyncIterator()
        let first = await iterator.next()
        let port = try #require(first ?? nil)

        let address = try ServerAddress(parsing: "127.0.0.1:\(port)")
        let task = Task { await failure { try await presentedCertificate(at: address) } }
        _ = await iterator.next()
        task.cancel()
        #expect(await task.value is CancellationError)
    }
}

// While the prompt for the local network is open, the system reports the connection as waiting.
@Test func onlyAClearNoEndsTheWait() {
    #expect(isFinal(.posix(.ECONNREFUSED), host: "192.168.1.10"))
    #expect(isFinal(.tls(errSSLProtocol), host: "192.168.1.10"))
    #expect(isFinal(.dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)), host: "nb.example.com"))
    for code in [POSIXErrorCode.ENETDOWN, .EHOSTUNREACH, .ENETUNREACH, .EPERM, .ETIMEDOUT] {
        #expect(!isFinal(.posix(code), host: "192.168.1.10"))
    }
    for host in ["nas.local", "nas"] {
        #expect(!isFinal(.dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)), host: host))
    }
    #expect(!isFinal(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)), host: "nb.example.com"))
}

// MARK: - Fingerprints

@Test func fingerprintForms() {
    #expect(Fingerprint.normal("AB:CD 01") == "abcd01")
    #expect(Fingerprint.display("abcd01") == "AB:CD:01")
    #expect(Fingerprint.display("AB:CD:01") == "AB:CD:01")
    #expect(Fingerprint.sha256(of: Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    #expect(Fingerprint.isComplete(Fingerprint.sha256(of: Data())))
    for text in ["", "ab", String(repeating: "g", count: 64), String(repeating: "٣", count: 64)] {
        #expect(!Fingerprint.isComplete(text))
    }
}

@Test func brokenCertificateHasNoIssuer() throws {
    #expect(CertificateSummary.issuer(inDER: Data()) == "")
    #expect(CertificateSummary.issuer(inDER: Data([0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF])) == "")
    #expect(CertificateSummary.issuer(inDER: Data([0x30, 0x88] + [UInt8](repeating: 0xFF, count: 8))) == "")
}
#endif
