import Foundation

public struct User: RawModel {
    public let id: String
    /// Without the field `password`.
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id, var fields = raw.object else { return nil }
        // Only the answer to creating a user has it. Dropped here, no dump or log can show it.
        fields["password"] = nil
        self.id = id
        self.raw = .object(fields)
    }

    /// Empty for a user who never got one. Service users have an empty email.
    public var name: String? { raw["name"]?.string }
    public var email: String? { raw["email"]?.string }
    public var role: String? { raw["role"]?.string }
    /// Says `active` for some users who wait for approval, so ask `isPending` first.
    public var status: String? { raw["status"]?.string }
    // Nil when unknown.
    public var autoGroupIDs: [String]? { raw["auto_groups"]?.strings }
    public var isServiceUser: Bool? { raw["is_service_user"]?.bool }
    public var isBlocked: Bool? { raw["is_blocked"]?.bool }
    /// Waits for approval. Only this field tells.
    public var isPending: Bool? { raw["pending_approval"]?.bool }
    public var isCurrent: Bool? { raw["is_current"]?.bool }
    /// False if the server left out something that saving would reset then.
    public var isEditable: Bool { RequestShape.user.isComplete(raw) }
    /// NetBird 0.86.0 leaves this at never with its built-in login.
    public var lastLogin: Date? { raw["last_login"]?.date }
    public var issued: String? { raw["issued"]?.string }
    /// Which login service the user comes from, `local` for the built-in one. Service users have none.
    public var loginSourceID: String? { raw["idp_id"]?.string }
}
