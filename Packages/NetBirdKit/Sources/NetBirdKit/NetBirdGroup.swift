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
    /// The server knows its group of all peers only by this name.
    static let nameOfAll = "All"

    public let id: String
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id else { return nil }
        self.id = id
        self.raw = raw
    }

    public var name: String? { raw["name"]?.string }
    public var issued: String? { raw["issued"]?.string }
    public var isAll: Bool { name == Self.nameOfAll }
    /// Nil when unknown.
    public var peerIDs: [String]? { raw["peers"]?.list(\.id) }
    /// Nil also when the group may have members that the answer does not show.
    public var allPeerIDs: [String]? { RequestShape.peerIDs(ofGroup: raw) }
    public var resources: [Resource]? { JSONValue.optionalList(raw["resources"], Resource.init) }
}
