import Foundation

/// Carries no text on purpose: the input may contain a password.
public enum AddressError: Error, Equatable, Sendable {
    case empty
    case notHTTPS
    case invalid
}

/// Where a server lives. HTTPS only, so host and port are all there is to keep.
public struct ServerAddress: Hashable, Codable, Sendable {
    /// Lower case, international names as punycode, IPv6 without brackets.
    public let host: String
    public let port: Int

    public init(parsing input: String) throws(AddressError) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw .empty }

        // Also without "//", or "http:" would read as a host named http.
        let lowercased = text.lowercased()
        guard !lowercased.hasPrefix("http:") else { throw .notHTTPS }
        guard !lowercased.hasPrefix("https:") || lowercased.hasPrefix("https://") else { throw .invalid }

        let spelled = text.contains("://") ? text : "https://" + text
        // "/api" is what people copy from the API docs.
        guard let components = URLComponents(string: spelled),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              ["", "/", "/api", "/api/"].contains(components.path),
              let host = Self.normalized(components.encodedHost ?? "")
        else { throw .invalid }

        // A number too large for Int leaves `port` nil, which must not turn into 443.
        if components.port == nil, let range = components.rangeOfPort, !range.isEmpty { throw .invalid }
        let port = components.port ?? 443
        guard (1...65535).contains(port) else { throw .invalid }

        self.host = host
        self.port = port
    }

    private static func normalized(_ encodedHost: String) -> String? {
        var host = encodedHost.lowercased()

        if host.hasPrefix("["), host.hasSuffix("]") {
            // inet_pton accepts a zone like "%en0", which means nothing on another device.
            host = String(host.dropFirst().dropLast())
            return host.contains("%") ? nil : canonicalIPv6(host)
        }

        // The fully qualified spelling of the same name.
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let isName = labels.allSatisfy { label in
            !label.isEmpty && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
        return isName ? host : nil
    }

    /// One spelling per address, so the keychain does not see two servers.
    private static func canonicalIPv6(_ text: String) -> String? {
        var address = in6_addr()
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_pton(AF_INET6, text, &address) == 1,
              inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil
        else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private var bracketedHost: String {
        host.contains(":") ? "[\(host)]" : host
    }

    public var origin: String {
        port == 443 ? "https://\(bracketedHost)" : "https://\(bracketedHost):\(port)"
    }

    public func url(path: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.encodedHost = bracketedHost
        components.port = port == 443 ? nil : port
        components.path = path.hasPrefix("/") ? path : "/" + path
        guard let url = components.url else {
            preconditionFailure("A checked host and an absolute path always make a URL")
        }
        return url
    }

    /// Whether iOS lets an app accept an untrusted certificate for this address after the user confirmed it.
    /// Elsewhere the certificate has to be installed on the device. Measured on iOS 27.2: names without a dot
    /// work, names like "nas.lan" do not. Of the IP addresses only private ones worked, public ones and
    /// 100.64.0.0/10 end in `.certificateRejected` even with a pin.
    public var allowsFingerprintConfirmation: Bool {
        var address = in_addr()
        if host.contains(":") || inet_pton(AF_INET, host, &address) == 1 { return true }
        return host.hasSuffix(".local") || (!host.contains(".") && host.contains { $0.isLetter })
    }

    private enum CodingKeys: String, CodingKey {
        case host, port
    }

    /// Stored and synced values go through the same checks as typed ones.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let host = try container.decode(String.self, forKey: .host)
        let port = try container.decode(Int.self, forKey: .port)
        let bracketed = host.contains(":") ? "[\(host)]" : host
        guard let address = try? ServerAddress(parsing: "https://\(bracketed):\(port)"),
              address.host == host, address.port == port
        else {
            throw DecodingError.dataCorruptedError(forKey: .host, in: container, debugDescription: "Not a server address")
        }
        self = address
    }
}
