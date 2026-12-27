#if os(macOS)
import CryptoKit
import Foundation
import Network
import Security
import Synchronization

/// Unchecked because `SecIdentity` is immutable, only not marked as such.
struct TestCertificate: @unchecked Sendable {
    let identity: SecIdentity
    let fingerprint: String

    /// Made fresh with the system's openssl, so no private key is ever part of the repository.
    init(name: String, subject: String? = nil, expired: Bool = false) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "carnelian-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        try """
        [ca]
        default_ca = test
        [test]
        database = index
        new_certs_dir = .
        serial = serial
        default_md = sha256
        policy = policy
        x509_extensions = extensions
        [policy]
        commonName = supplied
        organizationName = optional
        [req]
        distinguished_name = name
        [name]
        [extensions]
        subjectAltName = \(name)
        extendedKeyUsage = serverAuth
        """.write(to: folder.appending(path: "config"), atomically: true, encoding: .utf8)
        try "".write(to: folder.appending(path: "index"), atomically: true, encoding: .utf8)
        try "01".write(to: folder.appending(path: "serial"), atomically: true, encoding: .utf8)

        let days: (start: Double, end: Double) = expired ? (-20, -10) : (-1, 90)
        try Self.openssl(["req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", "key", "-out", "request",
                          "-config", "config", "-subj", subject ?? "/CN=Test server"], in: folder)
        try Self.openssl(["ca", "-batch", "-selfsign", "-config", "config", "-keyfile", "key", "-in", "request", "-out", "certificate",
                          "-startdate", Self.stamp(days.start), "-enddate", Self.stamp(days.end), "-notext"], in: folder)
        try Self.openssl(["x509", "-in", "certificate", "-outform", "DER", "-out", "der"], in: folder)
        try Self.openssl(["pkcs12", "-export", "-inkey", "key", "-in", "certificate", "-out", "p12", "-passout", "pass:test"], in: folder)

        // In memory only, or the key would land in the keychain of whoever runs the tests.
        let options = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true] as CFDictionary
        var items: CFArray?
        let status = SecPKCS12Import(try Data(contentsOf: folder.appending(path: "p12")) as CFData, options, &items)
        guard status == errSecSuccess,
              let item = (items as? [[String: Any]])?.first,
              let identity = item[kSecImportItemIdentity as String]
        else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        self.identity = identity as! SecIdentity

        let der = try Data(contentsOf: folder.appending(path: "der"))
        fingerprint = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    private static func stamp(_ days: Double) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return formatter.string(from: Date(timeIntervalSinceNow: days * 86_400))
    }

    private static func openssl(_ arguments: [String], in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/openssl")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let text = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "openssl", code: 1, userInfo: [NSLocalizedDescriptionKey: String(decoding: text, as: UTF8.self)])
        }
    }
}

/// An HTTPS server on the loopback address that remembers every request it got.
final class TLSTestServer: Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: String
    }

    enum Answer: Sendable {
        case http(Int, [String: String] = [:], body: String = "{}")
        case silence
        case hangUp
    }

    private struct State {
        var requests: [Request] = []
        var receivedBytes = 0
        var closedConnections = 0
        var clientCertificates = 0
    }

    private let state = Mutex(State())
    private let listener: NWListener
    private let queue = DispatchQueue(label: "TLSTestServer")
    private let answer: @Sendable (Request) -> Answer

    var requests: [Request] { state.withLock { $0.requests } }
    var receivedBytes: Int { state.withLock { $0.receivedBytes } }
    var closedConnections: Int { state.withLock { $0.closedConnections } }
    var clientCertificates: Int { state.withLock { $0.clientCertificates } }
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(
        _ certificate: TestCertificate,
        port: UInt16 = 0,
        asksForClientCertificate: Bool = false,
        newestTLS: tls_protocol_version_t = .TLSv13,
        answer: @escaping @Sendable (Request) -> Answer = { _ in .http(200) }
    ) async throws {
        self.answer = answer
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec_identity_create(certificate.identity)!)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, newestTLS)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")

        let parameters = NWParameters(tls: tls)
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!)
        if asksForClientCertificate {
            sec_protocol_options_set_peer_authentication_required(tls.securityProtocolOptions, true)
        }
        listener = try NWListener(using: parameters)
        if asksForClientCertificate {
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { [weak self] _, trust, complete in
                let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
                if chain?.isEmpty == false { self?.state.withLock { $0.clientCertificates += 1 } }
                complete(true)
            }, queue)
        }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }

        let (states, continuation) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.start(queue: queue)
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
    }

    deinit { listener.cancel() }

    /// Returns once the port is free again.
    func stop() async {
        await withCheckedContinuation { done in
            listener.stateUpdateHandler = { if case .cancelled = $0 { done.resume() } }
            listener.cancel()
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ earlier: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = earlier
            if let data {
                buffer.append(data)
                state.withLock { $0.receivedBytes += data.count }
            }
            if let (request, rest) = Self.parse(buffer) {
                state.withLock { $0.requests.append(request) }
                respond(answer(request), on: connection)
                buffer = rest
            }
            if isComplete || error != nil {
                state.withLock { $0.closedConnections += 1 }
                return connection.cancel()
            }
            read(connection, buffer)
        }
    }

    private func respond(_ answer: Answer, on connection: NWConnection) {
        switch answer {
        case .silence:
            break
        case .hangUp:
            connection.cancel()
        case .http(let status, let headers, let body):
            var lines = ["HTTP/1.1 \(status) Test", "Content-Length: \(body.utf8.count)", "Content-Type: application/json"]
            lines += headers.map { "\($0): \($1)" }
            let text = lines.joined(separator: "\r\n") + "\r\n\r\n" + body
            connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
        }
    }

    private static func parse(_ data: Data) -> (Request, Data)? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            headers[parts[0].lowercased()] = parts.count == 2 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        }
        let length = Int(headers["content-length"] ?? "") ?? 0
        let body = data[end.upperBound...]
        guard body.count >= length else { return nil }
        let request = Request(
            method: String(first[0]), path: String(first[1]), headers: headers,
            body: String(decoding: body.prefix(length), as: UTF8.self)
        )
        return (request, Data(body.dropFirst(length)))
    }
}

/// Sits in front of a server, or in place of one, without any key. From the given message of the client on it answers
/// everything with its own bytes. It keeps doing so on new connections, because URLSession tries a GET again.
final class Meddler: Sendable {
    static let junk = Data(repeating: 0x41, count: 200)
    /// A fatal TLS alert that anybody can send while the connection is not encrypted yet.
    static func alert(_ code: UInt8) -> Data { Data([0x15, 0x03, 0x03, 0x00, 0x02, 0x02, code]) }

    private final class Counter: Sendable {
        let messages = Mutex(0)
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "Meddler")

    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(inFrontOf target: UInt16?, fromMessage first: Int, says bytes: Data) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let counter = Counter()
        listener.newConnectionHandler = { [queue] client in
            let server = target.map { NWConnection(host: "127.0.0.1", port: .init(rawValue: $0)!, using: .tcp) }
            client.start(queue: queue)
            server?.start(queue: queue)
            Self.read(client) { data in
                guard let data else { return server?.cancel() ?? () }
                server?.send(content: data, completion: .contentProcessed { _ in })
                let count = counter.messages.withLock { $0 += 1; return $0 }
                if count >= first { client.send(content: bytes, completion: .contentProcessed { _ in }) }
            }
            guard let server else { return }
            Self.read(server) { data in
                guard let data else { return client.cancel() }
                guard counter.messages.withLock({ $0 }) < first else { return }
                client.send(content: data, completion: .contentProcessed { _ in })
            }
        }
        let (states, continuation) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.start(queue: queue)
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
    }

    deinit { listener.cancel() }

    /// Hands over nil once the connection is closed.
    private static func read(_ connection: NWConnection, _ handle: @escaping @Sendable (Data?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            if let data { handle(data) }
            if isComplete || error != nil {
                connection.cancel()
                return handle(nil)
            }
            read(connection, handle)
        }
    }
}
#endif
