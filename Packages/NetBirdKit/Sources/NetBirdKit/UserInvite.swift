import Foundation

public struct UserInvite: RawModel {
    public let id: String
    /// Without the field `invite_token`.
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id, var fields = raw.object else { return nil }
        // Whoever has it can take the account. The answer to creating an invite has it next to the other fields.
        fields["invite_token"] = nil
        self.id = id
        self.raw = .object(fields)
    }

    public var name: String? { raw["name"]?.string }
    public var email: String? { raw["email"]?.string }
    public var role: String? { raw["role"]?.string }
    // Nil when unknown.
    public var autoGroupIDs: [String]? { raw["auto_groups"]?.strings }
    public var expiresAt: Date? { raw["expires_at"]?.date }
    public var createdAt: Date? { raw["created_at"]?.date }
    public var isExpired: Bool? { raw["expired"]?.bool }
}
