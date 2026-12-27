import CryptoKit
import dnssd
import Foundation
import Network
import Security

/// SHA-256 of a certificate. Compared and stored as lower case hex, shown as capital pairs with colons.
public enum Fingerprint {
    public static func normal(_ text: String) -> String {
        text.lowercased().filter { $0 != ":" && !$0.isWhitespace }
    }

    public static func display(_ text: String) -> String {
        let digits = Array(normal(text).uppercased())
        return stride(from: 0, to: digits.count, by: 2)
            .map { String(digits[$0..<min($0 + 2, digits.count)]) }
            .joined(separator: ":")
    }

    /// Whether this is a full SHA-256 in any spelling.
    public static func isComplete(_ text: String) -> Bool {
        let digits = normal(text)
        return digits.count == 64 && digits.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    static func sha256(of certificate: Data) -> String {
        SHA256.hash(data: certificate).map { byte in
            let digits = String(byte, radix: 16)
            return digits.count == 1 ? "0" + digits : digits
        }.joined()
    }
}

/// What the user compares before confirming a certificate. Only the fingerprint proves anything, a server can put any name in.
public struct CertificateSummary: Hashable, Sendable {
    public let subject: String
    public let issuer: String
    public let validUntil: Date?
    /// Capital pairs with colons.
    public let sha256: String

    init(_ certificate: SecCertificate) {
        let der = SecCertificateCopyData(certificate) as Data
        subject = Self.short(SecCertificateCopySubjectSummary(certificate) as String? ?? "")
        issuer = Self.issuer(inDER: der)
        validUntil = SecCertificateCopyNotValidAfterDate(certificate) as Date?
        sha256 = Fingerprint.display(Fingerprint.sha256(of: der))
    }

    private static func short(_ name: String) -> String { String(name.prefix(200)) }

    /// The common name, or the organization if there is none. iOS has no call that reads the issuer as text.
    static func issuer(inDER der: Data) -> String {
        var file = DERReader(der)
        guard var certificate = file.next()?.reader, var fields = certificate.next()?.reader else { return "" }
        // Version (optional), serial number, signature algorithm, issuer.
        guard var field = fields.next() else { return "" }
        if field.tag == 0xA0 {
            guard let serial = fields.next() else { return "" }
            field = serial
        }
        guard fields.next() != nil, var names = fields.next()?.reader else { return "" }

        var found: [[UInt8]: String] = [:]
        while var set = names.next()?.reader {
            while var pair = set.next()?.reader {
                guard let type = pair.next(), type.tag == 0x06, let value = pair.next() else { continue }
                found[Array(type.content)] = value.text
            }
        }
        return short(found[[0x55, 0x04, 0x03]] ?? found[[0x55, 0x04, 0x0A]] ?? "")
    }
}

/// Reads one DER element after another. The data comes from an unknown server, so every length is checked.
private struct DERReader {
    struct Element {
        let tag: UInt8
        let content: Data

        var reader: DERReader { DERReader(content) }

        var text: String {
            // 0x1E is BMPString, all other usual ones read as UTF-8.
            tag == 0x1E ? String(data: content, encoding: .utf16BigEndian) ?? "" : String(decoding: content, as: UTF8.self)
        }
    }

    private var rest: Data

    init(_ data: Data) { rest = data }

    mutating func next() -> Element? {
        guard let tag = rest.popFirst(), let first = rest.popFirst() else { return nil }
        var length = Int(first)
        if first >= 0x80 {
            let count = Int(first & 0x7F)
            // Four bytes are far more than any certificate needs and cannot overflow.
            guard (1...4).contains(count), rest.count >= count else { return nil }
            length = rest.prefix(count).reduce(0) { $0 << 8 | Int($1) }
            rest = rest.dropFirst(count)
        }
        guard rest.count >= length else { return nil }
        defer { rest = rest.dropFirst(length) }
        return Element(tag: tag, content: rest.prefix(length))
    }
}

/// Whether a waiting connection is hopeless. Everything else may be the open prompt for the local network, which the
/// system reports as waiting too.
func isFinal(_ error: NWError, host: String) -> Bool {
    switch error {
    case .posix(let code): code == .ECONNREFUSED
    // The server answered already, so there is no prompt.
    case .tls: true
    // The prompt covers names from the local network only.
    case .dns(let code): code != kDNSServiceErr_PolicyDenied && host.contains(".") && !host.hasSuffix(".local")
    default: false
    }
}

/// Reads the certificate a server shows, trusted or not. It stops during the TLS handshake, so no request is ever sent.
public func presentedCertificate(at address: ServerAddress) async throws -> CertificateSummary {
    let queue = DispatchQueue(label: "presentedCertificate")
    let (answers, answer) = AsyncThrowingStream.makeStream(of: CertificateSummary.self)

    let tls = NWProtocolTLS.Options()
    // A resumed session would skip the certificate.
    sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
    sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
        let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
        if let leaf = chain?.first { answer.yield(CertificateSummary(leaf)) }
        answer.finish()
        complete(false)
    }, queue)

    let connection = NWConnection(
        host: NWEndpoint.Host(address.host),
        port: NWEndpoint.Port(rawValue: UInt16(address.port))!,
        using: NWParameters(tls: tls)
    )
    connection.stateUpdateHandler = { state in
        switch state {
        case .waiting(let error) where isFinal(error, host: address.host): answer.finish(throwing: APIError.unreachable)
        case .failed: answer.finish(throwing: APIError.unreachable)
        default: break
        }
    }
    answer.onTermination = { _ in connection.cancel() }
    queue.asyncAfter(deadline: .now() + 20) { answer.finish(throwing: APIError.unreachable) }
    connection.start(queue: queue)

    for try await summary in answers { return summary }
    try Task.checkCancellation()
    throw APIError.unreachable
}
