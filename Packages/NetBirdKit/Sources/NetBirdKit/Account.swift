/// `GET /api/accounts` answers with a list that holds just one.
public struct Account: RawModel {
    public let id: String
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id else { return nil }
        self.id = id
        self.raw = raw
    }

    // Nil when unknown.
    public var hasBuiltInLogin: Bool? { raw["settings"]?["embedded_idp_enabled"]?.bool }
    public var isLocalLoginDisabled: Bool? { raw["settings"]?["local_auth_disabled"]?.bool }
    /// Whether a change of a user's auto-assigned groups also moves the peers the user already has.
    public var movesPeersWithGroups: Bool? { raw["settings"]?["groups_propagation_enabled"]?.bool }
}
