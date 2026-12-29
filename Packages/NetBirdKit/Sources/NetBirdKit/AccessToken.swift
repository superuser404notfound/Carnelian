import Foundation

/// What the server shows about a token. The token itself comes only once, as a `Secret`.
public struct AccessToken: RawModel {
    public let id: String
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id else { return nil }
        self.id = id
        self.raw = raw
    }

    public var name: String? { raw["name"]?.string }
    public var expiresAt: Date? { raw["expiration_date"]?.date }
    public var createdAt: Date? { raw["created_at"]?.date }
    /// Nil also for a token that was never used.
    public var lastUsed: Date? { raw["last_used"]?.date }
}
