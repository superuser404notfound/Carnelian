import Darwin
import Foundation

/// The addresses of this device in a VPN. They are only compared here and never leave the device.
nonisolated enum DeviceAddresses {
    /// Of the utun interfaces, where every VPN app has its address.
    static func tunnels() -> Set<String> { addresses(ofInterfaces: "utun") }

    /// Of all interfaces whose name starts like this.
    static func addresses(ofInterfaces prefix: String) -> Set<String> {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var found: Set<String> = []
        for entry in sequence(first: first, next: { $0?.pointee.ifa_next }) {
            guard let interface = entry?.pointee, String(cString: interface.ifa_name).hasPrefix(prefix),
                  let address = interface.ifa_addr else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)),
                  getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let end = text.firstIndex(of: 0) ?? text.endIndex
            if let plain = normalized(String(decoding: text[..<end].map(UInt8.init(bitPattern:)), as: UTF8.self)) { found.insert(plain) }
        }
        return found
    }

    /// One way to write each address, without a prefix length or an interface. Nil if it is none.
    static func normalized(_ text: String) -> String? {
        let text = String(text.prefix { $0 != "/" && $0 != "%" })
        if isIPv4(text) { return text }
        var address = in6_addr()
        guard inet_pton(AF_INET6, text, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { $0.map { String(format: "%02x", $0) }.joined() }
    }

    static func isIPv4(_ text: String) -> Bool {
        var address = in_addr()
        return inet_pton(AF_INET, text, &address) == 1
    }

    static func isIPv6(_ text: String) -> Bool {
        var address = in6_addr()
        return inet_pton(AF_INET6, text, &address) == 1
    }
}
