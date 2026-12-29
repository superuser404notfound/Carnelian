import Foundation
import NetBirdKit
import Testing

/// Answers in the given order, so a request too many fails the test.
actor ScriptedTransport: HTTPTransport {
    enum Answer {
        case ok(String)
        case status(Int)
        case failure(URLError.Code)
        case refused(APIError)
    }

    private(set) var requests: [URLRequest] = []
    private var answers: [Answer]

    /// Told the number of each request while it is under way.
    private let onRequest: @Sendable (Int) -> Void

    init(_ answers: [Answer], onRequest: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.answers = answers
        self.onRequest = onRequest
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        onRequest(requests.count)
        guard !answers.isEmpty else {
            Issue.record("Unexpected \(request.httpMethod ?? "") \(request.url?.path() ?? "")")
            throw URLError(.cannotConnectToHost)
        }
        switch answers.removeFirst() {
        case .ok(let body): return (Data(body.utf8), response(request, 200))
        case .status(let status): return (Data(), response(request, status))
        case .failure(let code): throw URLError(code)
        case .refused(let error): throw error
        }
    }

    private func response(_ request: URLRequest, _ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    var log: [String] {
        requests.map { "\($0.httpMethod ?? "") \($0.url?.path() ?? "")" }
    }

    var bodies: [JSONValue] {
        requests.compactMap(\.httpBody).compactMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }
}

func failure<T>(_ body: () async throws(APIError) -> T) async -> APIError? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error
    }
}

func groupText(_ id: String, _ peers: [String], name: String = "lab", resources: String = "null") -> String {
    let members = peers.map { #"{"id":"\#($0)","name":"n"}"# }.joined(separator: ",")
    let count = resources == "null" ? #","resources_count":0"# : ""
    return #"{"id":"\#(id)","name":"\#(name)","issued":"api","peers_count":\#(peers.count),"peers":[\#(members)],"resources":\#(resources)\#(count),"x_future":7}"#
}
