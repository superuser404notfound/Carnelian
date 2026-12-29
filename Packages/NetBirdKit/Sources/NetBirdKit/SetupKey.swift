public struct SetupKey: RawModel {
    public let id: String
    /// Without the field `key`.
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id, var fields = raw.object else { return nil }
        // Whoever has the key can join the network. Dropped here, no dump or log can show it.
        fields["key"] = nil
        self.id = id
        self.raw = .object(fields)
    }

    public var name: String? { raw["name"]?.string }
    /// Nil when unknown.
    public var autoGroupIDs: [String]? { raw["auto_groups"]?.strings }
    public var isRevoked: Bool? { raw["revoked"]?.bool }
}
