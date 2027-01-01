import Foundation

/// A TCP socket on a loopback address, so nobody in the network can reach it. No call here waits.
///
/// These are plain sockets because the login needs both loopback addresses on one port. On an iPhone, a second
/// `NWListener` on a port fails with "Address already in use" although the first one has the other address. In the
/// simulator both work.
final class LoopbackSocket {
    enum Family: CaseIterable { case v4, v6 }

    struct Failure: Error, Equatable {
        /// The system's number, an `errno`.
        let code: Int32
    }

    private let descriptor: Int32
    private var events: (any DispatchSourceRead)?
    private(set) var isOpen = true

    private init(_ descriptor: Int32) { self.descriptor = descriptor }

    isolated deinit { close() }

    /// Without `SO_REUSEADDR`. With it the system also hands out a port that another app holds on all addresses.
    static func listening(on port: UInt16, _ family: Family) throws(Failure) -> LoopbackSocket {
        let socket = try new(family)
        // The IPv4 address has a socket of its own.
        if family == .v6 { try socket.set(IPPROTO_IPV6, IPV6_V6ONLY, Int32(1)) }
        try check(withAddress(port, family) { bind(socket.descriptor, $0, $1) })
        try check(listen(socket.descriptor, 16))
        return socket
    }

    /// The connection may still be on its way, `send` tells.
    static func connecting(to port: UInt16, _ family: Family) throws(Failure) -> LoopbackSocket {
        let socket = try new(family)
        do {
            try check(withAddress(port, family) { connect(socket.descriptor, $0, $1) })
        } catch where error.code != EINPROGRESS {
            throw error
        } catch {}
        return socket
    }

    /// Calls `act` on the main thread whenever there is something to accept or to read, and when the other side is gone.
    func onEvent(_ act: @escaping @MainActor () -> Void) {
        guard isOpen, events == nil else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated(act) }
        // Dispatch still uses the descriptor until then, and the number could belong to another file by now.
        source.setCancelHandler { [descriptor] in _ = Darwin.close(descriptor) }
        events = source
        source.activate()
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        if let events { events.cancel() } else { _ = Darwin.close(descriptor) }
        events = nil
    }

    /// Nil if nobody waits.
    func accept() throws(Failure) -> LoopbackSocket? {
        guard isOpen else { return nil }
        let descriptor: Int32
        do {
            descriptor = try Self.check(Darwin.accept(self.descriptor, nil, nil))
        } catch where [EAGAIN, EINTR, ECONNABORTED].contains(error.code) {
            return nil
        }
        let client = LoopbackSocket(descriptor)
        // Fails if the other side has hung up already.
        return (try? client.prepare()) == nil ? nil : client
    }

    /// Nil if there is nothing yet, empty at the end.
    func receive(atMost limit: Int) throws(Failure) -> Data? {
        guard isOpen else { return Data() }
        var bytes = [UInt8](repeating: 0, count: limit)
        let count = recv(descriptor, &bytes, limit, 0)
        if count >= 0 { return Data(bytes.prefix(count)) }
        let code = errno
        guard [EAGAIN, EINTR].contains(code) else { throw Failure(code: code) }
        return nil
    }

    /// False if the connection does not stand yet. Only for a few bytes on a new connection, these always fit.
    func send(_ data: Data) throws(Failure) -> Bool {
        guard isOpen else { throw Failure(code: EBADF) }
        let count = data.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
        if count == data.count { return true }
        let code = count < 0 ? errno : EMSGSIZE
        guard [ENOTCONN, EAGAIN, EINTR].contains(code) else { throw Failure(code: code) }
        return false
    }

    // MARK: The system's calls

    private static func new(_ family: Family) throws(Failure) -> LoopbackSocket {
        let socket = LoopbackSocket(try check(socket(family == .v4 ? AF_INET : AF_INET6, SOCK_STREAM, 0)))
        try socket.prepare()
        return socket
    }

    private func prepare() throws(Failure) {
        let flags = try Self.check(fcntl(descriptor, F_GETFL))
        try Self.check(fcntl(descriptor, F_SETFL, flags | O_NONBLOCK))
        // Writing to somebody who has hung up would end the app.
        try set(SOL_SOCKET, SO_NOSIGPIPE, Int32(1))
        // Closing drops the connection at once. Otherwise it keeps the port for 30 more seconds, and the next login
        // would take it for the one of another app.
        try set(SOL_SOCKET, SO_LINGER, linger(l_onoff: 1, l_linger: 0))
    }

    private func set<Value: BitwiseCopyable>(_ level: Int32, _ option: Int32, _ value: Value) throws(Failure) {
        var value = value
        try Self.check(setsockopt(descriptor, level, option, &value, socklen_t(MemoryLayout<Value>.size)))
    }

    private static func withAddress(
        _ port: UInt16, _ family: Family, _ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) -> Int32 {
        func pass<Address>(_ address: Address) -> Int32 {
            withUnsafePointer(to: address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, socklen_t(MemoryLayout<Address>.size)) }
            }
        }
        switch family {
        case .v4:
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            return pass(address)
        case .v6:
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            address.sin6_addr = in6addr_loopback
            return pass(address)
        }
    }

    @discardableResult
    private static func check(_ result: Int32) throws(Failure) -> Int32 {
        guard result >= 0 else { throw Failure(code: errno) }
        return result
    }
}
