import Foundation
import NetBirdKit

/// Requests that carry no login: they look at a server before there is one, and fetch the browser login.
struct OpenRequests {
    let address: ServerAddress
    let transport: any HTTPTransport

    /// The status and the JSON, or nil if it was something else.
    typealias Answer = (status: Int, body: JSONValue?)

    func get(_ path: String) async throws(APIError) -> Answer {
        try await send(URLRequest(url: address.url(path: path), timeoutInterval: 20))
    }

    func post(_ form: [(String, String)], to url: URL) async throws(APIError) -> Answer {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let pairs = form.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: plain) ?? "")" }
        request.httpBody = Data(pairs.joined(separator: "&").utf8)
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws(APIError) -> Answer {
        var request = request
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // The system's default would add details about the device.
        request.setValue("Carnelian", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await transport.send(request)
            return (response.statusCode, try? JSONDecoder().decode(JSONValue.self, from: data))
        } catch let error as APIError {
            throw error
        } catch {
            throw .unreachable
        }
    }

    func isSetupRequired() async throws(APIError) -> Bool {
        let answer = try await get("/api/instance")
        switch answer.status {
        case 200..<300:
            guard let isRequired = answer.body?["setup_required"]?.flag else { throw .unexpectedResponse }
            return isRequired
        // A server without this path. Whether it is NetBird at all shows when the user signs in.
        case 401, 403, 404, 405: return false
        case 500..<600: throw .serverFailure(status: answer.status)
        default: throw .unexpectedResponse
        }
    }
}

extension JSONValue {
    nonisolated var text: String? {
        if case .string(let value) = self { value } else { nil }
    }

    nonisolated var flag: Bool? {
        if case .bool(let value) = self { value } else { nil }
    }

    nonisolated var time: Date? {
        // "0001-01-01T00:00:00Z" is how the server says never.
        guard let text, !text.hasPrefix("0001-01-01") else { return nil }
        return (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle()))
    }
}
