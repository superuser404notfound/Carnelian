import Foundation

/// Puts one request on the wire. It may throw an `APIError` of its own, which the client passes on unchanged.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}
