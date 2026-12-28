import Foundation

public enum WriteMethod: String, Sendable {
    case post = "POST"
    case put = "PUT"
    case delete = "DELETE"
}

/// Talks to one server. Never retries, a write sent twice could be applied twice.
public struct APIClient: Sendable {
    private let address: ServerAddress
    private let credential: any CredentialProviding
    private let readOnly: @Sendable () -> Bool
    var isReadOnly: Bool { readOnly() }
    private let transport: any HTTPTransport
    private var deadline = WriteDeadline.none

    /// `isReadOnly` is asked again before every change, so a switch also counts for a client that is in use already.
    public init(
        address: ServerAddress,
        credential: any CredentialProviding,
        isReadOnly: @autoclosure @escaping @Sendable () -> Bool,
        transport: any HTTPTransport
    ) {
        self.address = address
        self.credential = credential
        readOnly = isReadOnly
        self.transport = transport
    }

    /// The same client for one confirmed change. Past the deadline it sends nothing more, no reads either, and throws
    /// `.deadlinePassed`.
    public func limited(by deadline: WriteDeadline) -> APIClient {
        var client = self
        client.deadline = deadline
        return client
    }

    /// Sends nothing once its task is cancelled. A cancelled call throws `.unreachable`, so check `Task.isCancelled`
    /// before showing it.
    public func get(_ path: String) async throws(APIError) -> JSONValue {
        try await send("GET", path, body: nil, isWrite: false)
    }

    /// `.outcomeUnknown` means the server may or may not have made the change. Load again to find out.
    public func write(_ method: WriteMethod, _ path: String, body: JSONValue?) async throws(APIError) -> JSONValue {
        guard !isReadOnly else { throw .readOnly }
        return try await send(method.rawValue, path, body: body, isWrite: true)
    }

    /// For IDs in paths. They are server data and must not reach another endpoint.
    public static func pathComponent(_ id: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_~")
        return id.addingPercentEncoding(withAllowedCharacters: plain) ?? ""
    }

    private func send(
        _ method: String,
        _ path: String,
        body: JSONValue?,
        isWrite: Bool
    ) async throws(APIError) -> JSONValue {
        if deadline.isOver { throw .deadlinePassed }
        var request = try request(method, path, body: body)
        let authorization = try await credential.credential().authorization
        // Whoever cancels a read wants no request any more, so the token must not leave with one.
        if !isWrite, Task.isCancelled { throw .unreachable }
        // The login can take its time.
        if deadline.isOver { throw .deadlinePassed }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch let error as APIError {
            throw error
        } catch {
            throw isWrite && !Self.neverArrived(error) ? .outcomeUnknown : .unreachable
        }
        return try await Self.read(data, status: response.statusCode, isWrite: isWrite)
    }

    private func request(_ method: String, _ path: String, body: JSONValue?) throws(APIError) -> URLRequest {
        guard Self.staysInAPI(path),
              let url = URL(string: address.origin + path, encodingInvalidCharacters: false)
        else { throw .unexpectedResponse }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let body {
            guard let data = try? JSONEncoder().encode(body) else { throw .unexpectedResponse }
            request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// The server decodes a path before it routes it, so an encoded "/" or ".." still moves the request.
    private static func staysInAPI(_ path: String) -> Bool {
        let beforeQuery = path.prefix { $0 != "?" }
        guard beforeQuery.hasPrefix("/api/"), !path.contains("#") else { return false }
        return beforeQuery.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            guard let decoded = part.removingPercentEncoding else { return false }
            return !["", ".", ".."].contains(decoded) && !decoded.contains("/")
        }
    }

    /// Only the app and its version. The system's default would add OS details.
    private static let userAgent = userAgent(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)

    static func userAgent(version: String?) -> String { version.map { "Carnelian/\($0)" } ?? "Carnelian" }

    /// True only for failures that prove the server never got the request.
    private static func neverArrived(_ error: any Error) -> Bool {
        switch (error as? URLError)?.code {
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
             .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
             .clientCertificateRejected, .clientCertificateRequired:
            true
        default:
            false
        }
    }

    /// Concurrent, or a large list would be decoded on the main thread of the screen that asked for it.
    @concurrent private static func read(_ data: Data, status: Int, isWrite: Bool) async throws(APIError) -> JSONValue {
        switch status {
        case 200..<300:
            if data.isEmpty, isWrite { return .null }
            guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
                throw isWrite ? .outcomeUnknown : .unexpectedResponse
            }
            return value
        case 300..<400: throw .redirectRefused
        case 401: throw .unauthorized
        case 403: throw .forbidden
        // A deleted or unknown token. The message holds the token's hash, so it must not leave this method.
        case 404 where message(in: data).hasPrefix("invalid token"): throw .unauthorized
        case 404: throw .notFound
        case 405, 501: throw .unsupportedByServer
        case 400..<500: throw .rejected(message: message(in: data))
        // A proxy answers these, and the server behind it may have done the work.
        // 520 to 524 are Cloudflare's own.
        case 502, 503, 504, 520...524: throw isWrite ? .outcomeUnknown : .serverFailure(status: status)
        case 500..<600: throw .serverFailure(status: status)
        default: throw .unexpectedResponse
        }
    }

    private static func message(in data: Data) -> String {
        let body = try? JSONDecoder().decode(JSONValue.self, from: data)
        return String((body?["message"]?.string ?? "").prefix(500))
    }
}

// The default mirror would show the server and the credential provider, and with it whatever the provider holds.
extension APIClient: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { isReadOnly ? "APIClient(read only)" : "APIClient" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}
