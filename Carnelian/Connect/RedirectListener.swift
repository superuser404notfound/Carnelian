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

    private static let maxRequestSize = 8192
    private static let maxConnections = 8

    let port: UInt16
    /// Where the browser goes at the end, which closes the sheet.
    let callback: URL
    private(set) var redirect: Redirect?

    private let state: String
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var isClosed = false
    private var returns: Task<Void, Never>?

    /// Takes the first free port. Nil if there is none.
    init?(ports: [UInt16], state: String, scheme: String) async {
        self.state = state
        guard let callback = URL(string: "\(scheme):/signed-in?id=\(BrowserLogin.randomText())") else { return nil }
        self.callback = callback
        var found: (UInt16, NWListener)?
        for port in ports where found == nil {
            if let listener = await Self.listen(on: port) { found = (port, listener) }
        }
        guard let (port, listener) = found else { return nil }
        self.port = port
        take(listener)
        returns = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UIApplication.willEnterForegroundNotification).map({ _ in }) {
                await self?.listenAgain()
            }
        }
    }

    isolated deinit { close() }

    func close() {
        isClosed = true
        returns?.cancel()
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections = [:]
    }

    // MARK: The port

    /// Bound to the loopback address, so nobody in the network can reach it.
    private static func listen(on port: UInt16) async -> NWListener? {
        guard let port = NWEndpoint.Port(rawValue: port) else { return nil }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        let (answers, answer) = AsyncStream.makeStream(of: Bool.self)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: answer.yield(true)
            case .failed, .waiting, .cancelled: answer.yield(false)
            default: break
            }
        }
        // Without one, the listener fails. Nobody knows the port yet.
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: .main)
        for await isReady in answers {
            if isReady { return listener }
            break
        }
        listener.cancel()
        return nil
    }

    private func take(_ listener: NWListener) {
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { return connection.cancel() }
                self.accept(connection)
            }
        }
    }

    /// iOS may take the socket away while the app is suspended, for example during a trip to a password app. The login
    /// page knows this port already, so it has to be the same one.
    private func listenAgain() async {
        guard !isClosed, redirect == nil, let old = listener else { return }
        let (ends, end) = AsyncStream.makeStream(of: Void.self)
        old.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed: end.finish()
            default: break
            }
        }
        old.cancel()
        let limit = Task {
            try? await Task.sleep(for: .seconds(1))
            end.finish()
        }
        for await _ in ends {}
        limit.cancel()
        guard !isClosed else { return }
        guard let new = await Self.listen(on: port) else { return SafeLog.event("login port not available again") }
        if isClosed { new.cancel() } else { take(new) }
    }

    // MARK: Requests

    private func accept(_ connection: NWConnection) {
        guard !isClosed, connections.count < Self.maxConnections else { return connection.cancel() }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed, .cancelled: self?.connections[id] = nil
                default: break
                }
            }
        }
        connection.start(queue: .main)
        read(connection, Data())
        // One that says nothing must not keep its place.
        Task { [weak connection] in
            try? await Task.sleep(for: .seconds(10))
            connection?.cancel()
        }
    }

    private func read(_ connection: NWConnection, _ before: Data) {
        let room = Self.maxRequestSize + 1 - before.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: room) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self else { return connection.cancel() }
                let request = before + (data ?? Data())
                if request.count > Self.maxRequestSize {
                    self.send(.error("431 Request Header Fields Too Large"), on: connection)
                } else if request.firstRange(of: Data("\r\n\r\n".utf8)) != nil {
                    self.send(self.reply(to: String(decoding: request, as: UTF8.self)), on: connection)
                } else if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.read(connection, request)
                }
            }
        }
    }

    private func reply(to request: String) -> Reply {
        let lines = request.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return .error("400 Bad Request") }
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
