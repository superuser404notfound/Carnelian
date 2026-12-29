public struct User: RawModel {
    public let id: String
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id else { return nil }
        self.id = id
        self.raw = raw
    }

    /// Empty for a user who never got one. Service users have an empty email.
    public var name: String? { raw["name"]?.string }
    public var email: String? { raw["email"]?.string }
    /// Nil when unknown.
    public var autoGroupIDs: [String]? { raw["auto_groups"]?.strings }
}
