public struct Resource: Identifiable, Hashable, Sendable {
    public let id: String
    public let type: String?

    public init(id: String, type: String?) {
        self.id = id
        self.type = type
    }

    init?(raw: JSONValue) {
        guard let id = raw.id else { return nil }
        self.init(id: id, type: raw["type"]?.string)
    }
}

/// Not called `Group`, which would clash with SwiftUI.
public struct NetBirdGroup: RawModel {
    public let id: String
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id else { return nil }
        self.id = id
        self.raw = raw
    }

    public var name: String? { raw["name"]?.string }
    public var issued: String? { raw["issued"]?.string }
    public var isAll: Bool { name == "All" }
    public var peerIDs: [String] { raw["peers"]?.array?.compactMap(\.id) ?? [] }
    public var resources: [Resource] { raw["resources"]?.array?.compactMap(Resource.init) ?? [] }
}
