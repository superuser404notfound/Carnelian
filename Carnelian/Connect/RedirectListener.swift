import Foundation
import Network
import UIKit

/// Waits on this device for the browser to come back from the login page.
///
/// Every app and every web page on the device can talk to this port. So only the one redirect with our `state` counts,
/// and the way back into the app carries nothing but a random value.
final class RedirectListener {
    enum Redirect: Equatable {
        case code(String)
        /// The login page said no, in its own words.
        case refused(String)
    }

    private enum Reply {
        case back
        case error(String)
    }

    private enum Attempt {
        case open(NWListener)
        case taken
        /// This device does not have the address.
        case missing
    }

    private final class Client {
        let connection: NWConnection
        var hasSpoken = false
        init(_ connection: NWConnection) { self.connection = connection }
    }

    private static let maxRequestSize = 8192
    private static let maxClients = 8

    let port: UInt16
    /// Where the browser goes at the end, which closes the sheet.
    let callback: URL
    private(set) var redirect: Redirect?
    /// The port went to somebody else while the app was away.
    private(set) var isLost = false
    var onLoss: () -> Void = {}

    private let state: String
    private var listeners: [IPAddressFamily: NWListener]
    /// The oldest first.
    private var clients: [Client] = []
    private var isClosed = false
    private var returns: Task<Void, Never>?
    /// Paths of the app's own requests, and those that came in.
    private var checks: Set<String> = []
    private var passed: Set<String> = []

    var sockets: [NWListener] { IPAddressFamily.allCases.compactMap { listeners[$0] } }

    /// Takes the first free port. Nil if there is none.
    init?(ports: [UInt16], state: String, scheme: String) async {
        self.state = state
        guard let callback = URL(string: "\(scheme):/signed-in?id=\(BrowserLogin.randomText())") else { return nil }
        self.callback = callback
        var found: (port: UInt16, listeners: [IPAddressFamily: NWListener])?
        for port in ports where found == nil {
            if let listeners = await Self.listen(on: port) { found = (port, listeners) }
        }
        guard let found else { return nil }
        port = found.port
        listeners = found.listeners
        found.listeners.values.forEach(take)
        returns = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UIApplication.willEnterForegroundNotification).map({ _ in }) {
                await self?.checkSockets()
            }
        }
    }

    isolated deinit { close() }

    func close() {
        isClosed = true
        returns?.cancel()
        for listener in listeners.values { listener.cancel() }
        listeners = [:]
        for client in clients { client.connection.cancel() }
        clients = []
    }

    // MARK: The port

    /// `localhost` can mean both, and whoever has the other one would get the code.
    private enum IPAddressFamily: CaseIterable {
        case v4, v6

        var loopback: NWEndpoint.Host {
            switch self {
            case .v4: .ipv4(.loopback)
            case .v6: .ipv6(.loopback)
            }
        }
    }

    /// Nil if somebody has the port on one of the addresses.
    private static func listen(on port: UInt16) async -> [IPAddressFamily: NWListener]? {
        var open: [IPAddressFamily: NWListener] = [:]
        for family in IPAddressFamily.allCases {
            switch await listen(on: port, family) {
            case .open(let listener): open[family] = listener
            case .missing where family == .v6: break
            case .taken, .missing:
                open.values.forEach { $0.cancel() }
                return nil
            }
        }
        return open
    }

    /// Bound to a loopback address, so nobody in the network can reach it.
    private static func listen(on port: UInt16, _ family: IPAddressFamily) async -> Attempt {
        guard let port = NWEndpoint.Port(rawValue: port) else { return .taken }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: family.loopback, port: port)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            return failure(error)
        }
        let (answers, answer) = AsyncStream.makeStream(of: (any Error)?.self)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: answer.yield(nil)
            case .failed(let error), .waiting(let error): answer.yield(error)
            case .cancelled: answer.yield(CancellationError())
            default: break
            }
        }
        // Without one, the listener fails. Nobody knows the port yet.
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: .main)
        for await problem in answers {
            guard let problem else { return .open(listener) }
            listener.cancel()
            return failure(problem)
        }
        listener.cancel()
        return .taken
    }

    private static func failure(_ error: any Error) -> Attempt {
        guard case .posix(let code)? = error as? NWError else { return .taken }
        return [.EADDRNOTAVAIL, .EAFNOSUPPORT, .EPROTONOSUPPORT].contains(code) ? .missing : .taken
    }

    private func take(_ listener: NWListener) {
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { return connection.cancel() }
                self.accept(connection)
            }
        }
    }

    // MARK: Return to the app

    /// iOS may take the sockets away while the app is suspended, for example during a trip to a password app. The
    /// login page knows this port already, so it has to be the same one.
    private func checkSockets() async {
        for family in IPAddressFamily.allCases {
            guard !isClosed, redirect == nil, let listener = listeners[family] else { continue }
            if await works(family) { continue }
            listener.cancel()
            guard await open(family) else {
                // Somebody else would get the redirect, so nobody may type a password for it.
                if !isClosed, redirect == nil {
                    close()
                    isLost = true
                    onLoss()
                }
                return
            }
        }
    }

    /// A socket that iOS took away does not always say so, and a connection alone could have reached another app. So
    /// the app sends itself a request and sees whether it arrives.
    private func works(_ family: IPAddressFamily) async -> Bool {
        let path = "/\(BrowserLogin.randomText())"
        checks.insert(path)
        defer {
            checks.remove(path)
            passed.remove(path)
        }
        guard let port = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: family.loopback, port: port, using: .tcp)
        connection.start(queue: .main)
        connection.send(content: Data("GET \(path) HTTP/1.1\r\n\r\n".utf8), completion: .idempotent)
        defer { connection.cancel() }
        for _ in 0..<50 where !passed.contains(path) {
            if isClosed || Self.hasFailed(connection) { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return passed.contains(path)
    }

    private static func hasFailed(_ connection: NWConnection) -> Bool {
        switch connection.state {
        case .waiting, .failed, .cancelled: true
        default: false
        }
    }

    /// For up to two seconds, because the system lets go of the old socket only after a moment. Counted in tries: the
    /// clock goes on while the app is suspended again.
    private func open(_ family: IPAddressFamily) async -> Bool {
        for _ in 0..<40 {
            if case .open(let listener) = await Self.listen(on: port, family) {
                if isClosed {
                    listener.cancel()
                } else {
                    listeners[family] = listener
                    take(listener)
                }
                return true
            }
            if isClosed { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    // MARK: Requests

    private func accept(_ connection: NWConnection) {
        guard !isClosed else { return connection.cancel() }
        // The browser speaks at once. Whoever only holds a place must not keep it out.
        if clients.count >= Self.maxClients { remove(clients.first { !$0.hasSpoken } ?? clients[0]) }
        let client = Client(connection)
        clients.append(client)
        connection.stateUpdateHandler = { [weak self, weak client] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed, .cancelled: self?.clients.removeAll { $0 === client }
                default: break
                }
            }
        }
        connection.start(queue: .main)
        read(client, Data())
        Task { [weak self, weak client] in
            try? await Task.sleep(for: .seconds(10))
            if let client { self?.remove(client) }
        }
    }

    private func remove(_ client: Client) {
        guard clients.contains(where: { $0 === client }) else { return }
        clients.removeAll { $0 === client }
        client.connection.cancel()
    }

    private func read(_ client: Client, _ before: Data) {
        let connection = client.connection
        let room = Self.maxRequestSize + 1 - before.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: room) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self else { return connection.cancel() }
                let request = before + (data ?? Data())
                if !request.isEmpty { client.hasSpoken = true }
                if request.count > Self.maxRequestSize {
                    self.send(.error("431 Request Header Fields Too Large"), on: connection)
                } else if request.firstRange(of: Data("\r\n\r\n".utf8)) != nil {
                    self.send(self.reply(to: String(decoding: request, as: UTF8.self)), on: connection)
                } else if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.read(client, request)
                }
            }
        }
    }

    private func reply(to request: String) -> Reply {
        let lines = request.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return .error("400 Bad Request") }
        if checks.contains(String(parts[1])) {
            passed.insert(String(parts[1]))
            return .error("404 Not Found")
        }
        guard parts[0] == "GET" else { return .error("405 Method Not Allowed") }
        // A web page can point a name of its own at this device, and would show up with that name.
        let hosts = lines.filter { $0.lowercased().hasPrefix("host:") }.map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }
        guard hosts == ["localhost:\(port)"] else { return .error("400 Bad Request") }
        guard let url = URLComponents(string: String(parts[1])), url.host == nil, url.path == "/" else { return .error("404 Not Found") }

        func only(_ name: String) -> String? {
            let values = (url.queryItems ?? []).filter { $0.name == name }
            return values.count == 1 ? values[0].value : nil
        }
        guard redirect == nil, only("state") == state else { return .error("400 Bad Request") }
        if let code = only("code"), !code.isEmpty {
            redirect = .code(code)
        } else if let error = only("error") {
            redirect = .refused(only("error_description") ?? error)
        } else {
            return .error("400 Bad Request")
        }
        return .back
    }

    private func send(_ reply: Reply, on connection: NWConnection) {
        let head = switch reply {
        case .back: "302 Found\r\nLocation: \(callback.absoluteString)"
        case .error(let status): status
        }
        let text = "HTTP/1.1 \(head)\r\nCache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(text.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
