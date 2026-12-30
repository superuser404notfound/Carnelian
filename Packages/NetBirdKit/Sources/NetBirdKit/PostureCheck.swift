/// What a device has to fulfil before a policy counts for it.
public struct PostureCheck: RawModel {
    public let id: String
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id else { return nil }
        self.id = id
        self.raw = raw
    }

    public var name: String? { raw["name"]?.string }
    public var description: String? { raw["description"]?.string }
}
