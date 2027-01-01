import Foundation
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

    private final class Client {
        let socket: LoopbackSocket
        let family: LoopbackSocket.Family
        var request = Data()
        var hasSpoken = false
        var isAnswered = false
        /// This one brought the redirect.
        var isBrowser = false

        init(_ socket: LoopbackSocket, _ family: LoopbackSocket.Family) { (self.socket, self.family) = (socket, family) }
    }

    /// The tests put failures in here.
    typealias Opener = (_ port: UInt16, _ family: LoopbackSocket.Family) throws(LoopbackSocket.Failure) -> LoopbackSocket

    private static let maxRequestSize = 8192
    private static let maxClients = 8
    private static let maxBreaks = 5

    let port: UInt16
    /// Where the browser goes at the end, which closes the sheet.
    let callback: URL
    private(set) var redirect: Redirect?
    /// Why the port is gone: somebody else took it while the app was away, or the device did not open it again.
    private(set) var loss: BrowserLoginError?
    var onLoss: () -> Void = {}

    private let state: String
    private let open: Opener
    private var listeners: [LoopbackSocket.Family: LoopbackSocket]
    /// The oldest first.
    private var clients: [Client] = []
    private var isClosed = false
    /// Each look at the sockets waits for the one before, so nothing is opened twice.
    private let looks = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    /// How often a listener broke without a connection in between.
    private var breaks: [LoopbackSocket.Family: Int] = [:]
    private var looking: Task<Void, Never>?
    private var returns: Task<Void, Never>?
    /// Paths of the app's own requests, and those that came in.
    private var checks: Set<String> = []
    private var passed: Set<String> = []

    var sockets: [LoopbackSocket] { LoopbackSocket.Family.allCases.compactMap { listeners[$0] } }

    /// Takes the first port that it gets.
    init(
        ports: [UInt16], state: String, scheme: String,
        open: @escaping Opener = { port, family throws(LoopbackSocket.Failure) in try .listening(on: port, family) }
    ) throws(BrowserLoginError) {
        guard let callback = URL(string: "\(scheme):/signed-in?id=\(BrowserLogin.randomText())") else { throw .failed }
        var problem = BrowserLoginError.portsInUse
        var found: (port: UInt16, listeners: [LoopbackSocket.Family: LoopbackSocket])?
        for port in ports where found == nil {
            do throws(LoopbackSocket.Failure) {
                found = (port, try Self.listen(on: port, open))
            } catch {
                SafeLog.event("login port not opened", code: Int(error.code))
                // "Another app has both" would be wrong as soon as one port fails for another reason.
                if problem == .portsInUse { problem = Self.problem(error) }
            }
        }
        guard let found else { throw problem }
        self.state = state
        self.callback = callback
        self.open = open
        port = found.port
        listeners = found.listeners
        for (family, listener) in found.listeners { take(listener, family) }
        looking = Task { [weak self, looks = looks.stream] in
            for await _ in looks { await self?.checkSockets() }
        }
        returns = Task { [look = looks.continuation] in
            for await _ in NotificationCenter.default.notifications(named: UIApplication.willEnterForegroundNotification).map({ _ in }) {
                look.yield()
            }
        }
    }

    isolated deinit { close() }

    func close() {
        isClosed = true
        returns?.cancel()
        looking?.cancel()
        for listener in listeners.values { listener.close() }
        listeners = [:]
        for client in clients { client.socket.close() }
        clients = []
    }

    // MARK: The port

    /// On both loopback addresses. `localhost` can mean either, and whoever has the other one would get the code.
    private static func listen(
        on port: UInt16, _ open: Opener
    ) throws(LoopbackSocket.Failure) -> [LoopbackSocket.Family: LoopbackSocket] {
        var listeners = [LoopbackSocket.Family.v4: try open(port, .v4)]
        do throws(LoopbackSocket.Failure) {
            listeners[.v6] = try open(port, .v6)
        } catch where [EADDRNOTAVAIL, EAFNOSUPPORT, EPROTONOSUPPORT].contains(error.code) {
            // This device has no ::1, so nobody else can have it either.
            SafeLog.event("login port without IPv6", code: Int(error.code))
        } catch {
            listeners[.v4]?.close()
            throw error
        }
        return listeners
    }

    private static func problem(_ failure: LoopbackSocket.Failure) -> BrowserLoginError {
        failure.code == EADDRINUSE ? .portsInUse : .portNotOpened(code: failure.code)
    }

    private func take(_ listener: LoopbackSocket, _ family: LoopbackSocket.Family) {
        listener.onEvent { [weak self, weak listener] in
            guard let self, let listener else { return }
            do throws(LoopbackSocket.Failure) {
                guard let socket = try listener.accept() else { return }
                breaks[family] = nil
                accept(socket, family)
            } catch {
                SafeLog.event("login port broken", code: Int(error.code))
                // It would fail again at once, and for ever. A new one may work.
                listener.close()
                breaks[family, default: 0] += 1
                // That does not help when the system has run out of something.
                if breaks[family, default: 0] >= Self.maxBreaks || [EMFILE, ENFILE, ENOBUFS, ENOMEM].contains(error.code) { return lose(error) }
                looks.continuation.yield()
            }
        }
    }

    /// Without its port the redirect goes nowhere, or to somebody else. So nobody may type a password for it.
    private func lose(_ failure: LoopbackSocket.Failure) {
        guard !isClosed, redirect == nil else { return }
        SafeLog.event("login port lost", code: Int(failure.code))
        close()
        loss = Self.problem(failure)
        onLoss()
    }

    // MARK: Return to the app

    /// iOS may take the sockets away while the app is suspended, for example during a trip to a password app. The
    /// login page knows this port already, so it has to be the same one.
    private func checkSockets() async {
        for family in LoopbackSocket.Family.allCases {
            guard !isClosed, redirect == nil, let listener = listeners[family] else { continue }
            if listener.isOpen, await works(family) { continue }
            // The redirect can come during the check, and closing would cut off the answer to it.
            guard !isClosed, redirect == nil else { return }
            listener.close()
            // They share the port with the listener, and nobody gets it while one of them is open.
            for client in clients where client.family == family { remove(client) }
            if let failure = await openAgain(family) { return lose(failure) }
        }
    }

    /// A socket that iOS took away does not say so, and a connection alone could have reached another app. So the app
    /// sends itself a request and sees whether it arrives.
    private func works(_ family: LoopbackSocket.Family) async -> Bool {
        let path = "/\(BrowserLogin.randomText())"
        checks.insert(path)
        defer {
            checks.remove(path)
            passed.remove(path)
        }
        do throws(LoopbackSocket.Failure) {
            let socket = try LoopbackSocket.connecting(to: port, family)
            defer { socket.close() }
            var isSent = false
            for _ in 0..<50 where !passed.contains(path) {
                if isClosed { return false }
                if !isSent { isSent = try socket.send(Data("GET \(path) HTTP/1.1\r\n\r\n".utf8)) }
                try? await Task.sleep(for: .milliseconds(20))
            }
        } catch {
            return false
        }
        return passed.contains(path)
    }

    /// For up to two seconds, because the system lets go of the old socket only after a moment. Counted in tries: the
    /// clock goes on while the app is suspended again. Returns what stopped the last one.
    private func openAgain(_ family: LoopbackSocket.Family) async -> LoopbackSocket.Failure? {
        var failure: LoopbackSocket.Failure?
        for _ in 0..<40 where !isClosed {
            do throws(LoopbackSocket.Failure) {
                let listener = try open(port, family)
                listeners[family] = listener
                take(listener, family)
                return nil
            } catch {
                failure = error
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return failure
    }

    // MARK: Requests

    private func accept(_ socket: LoopbackSocket, _ family: LoopbackSocket.Family) {
        guard !isClosed else { return socket.close() }
        // The browser speaks at once. Whoever has an answer or only holds a place must not keep it out.
        if clients.count >= Self.maxClients, let client = clients.first(where: { $0.isAnswered && !$0.isBrowser })
            ?? clients.first(where: { !$0.hasSpoken }) ?? clients.first(where: { !$0.isBrowser }) { remove(client) }
        let client = Client(socket, family)
        clients.append(client)
        socket.onEvent { [weak self, weak client] in
            if let client { self?.read(client) }
        }
        remove(client, after: .seconds(10))
    }

    private func remove(_ client: Client) {
        client.socket.close()
        clients.removeAll { $0 === client }
    }

    private func remove(_ client: Client, after time: Duration) {
        Task { [weak self, weak client] in
            try? await Task.sleep(for: time)
            if let client { self?.remove(client) }
        }
    }

    private func read(_ client: Client) {
        let data: Data
        do throws(LoopbackSocket.Failure) {
            guard let new = try client.socket.receive(atMost: Self.maxRequestSize + 1 - client.request.count) else { return }
            data = new
        } catch {
            return remove(client)
        }
        guard !data.isEmpty else { return remove(client) }
        // What comes after the answer does not count.
        guard !client.isAnswered else { return }
        client.hasSpoken = true
        client.request += data
        if client.request.count > Self.maxRequestSize {
            send(.error("431 Request Header Fields Too Large"), to: client)
        } else if client.request.firstRange(of: Data("\r\n\r\n".utf8)) != nil {
            send(reply(to: String(decoding: client.request, as: UTF8.self)), to: client)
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

    private func send(_ reply: Reply, to client: Client) {
        let head = switch reply {
        case .back: "302 Found\r\nLocation: \(callback.absoluteString)"
        case .error(let status): status
        }
        let text = "HTTP/1.1 \(head)\r\nCache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        client.isAnswered = true
        if case .back = reply { client.isBrowser = true }
        client.request = Data()
        guard (try? client.socket.send(Data(text.utf8))) == true else { return remove(client) }
        // Closing drops the connection, so the other side gets a moment to read and to hang up first.
        remove(client, after: .seconds(1))
    }
}
