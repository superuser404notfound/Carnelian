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
    /// Elsewhere the certificate has to be installed on the device. The private ranges are measured on iOS 27.2.
    /// 100.64.0.0/10, where NetBird puts its peers, does not work there. Not measured: ::1 and IPv4-mapped
    /// addresses, taken to behave like their IPv4 side, and link-local, which counts as no.
    public var allowsFingerprintConfirmation: Bool {
        var v4 = in_addr()
        // Other spellings like "0x08080808", "127.1" or "010.0.0.1", which not everybody reads as the same address.
        let isOctets = host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { UInt8($0).map(String.init) == String($0) }
        if !isOctets, inet_aton(host, &v4) == 1 || host.wholeMatch(of: /0x[0-9a-f]+/) != nil { return false }
        if inet_pton(AF_INET, host, &v4) == 1 {
            return Self.isPrivate(v4: withUnsafeBytes(of: v4) { Array($0) })
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            if bytes.starts(with: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF]) {
                return Self.isPrivate(v4: Array(bytes.suffix(4)))
            }
            let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
            return isLoopback || bytes[0] & 0xFE == 0xFC
        }
        // Digits alone are a number, not a name.
        return host.hasSuffix(".local") || (!host.contains(".") && host.contains { $0.isLetter })
    }

    private static func isPrivate(v4 bytes: [UInt8]) -> Bool {
        switch (bytes[0], bytes[1]) {
        case (127, _), (10, _), (172, 16...31), (192, 168): true
        default: false
        }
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
