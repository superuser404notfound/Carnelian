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

/// A member as its group shows it.
public struct PeerReference: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String?

    public init(id: String, name: String?) {
        self.id = id
        self.name = name
    }
}

/// Not called `Group`, which would clash with SwiftUI.
public struct NetBirdGroup: RawModel {
    /// The server knows its group of all peers only by this name.
    public static let nameOfAll = "All"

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
    /// False if the server left out something that saving would reset then. The group All cannot be changed either way.
    public var isEditable: Bool { RequestShape.group.isComplete(raw) }
    /// The members that can be read. The group may have more, see `allPeerIDs`.
    public var peers: [PeerReference] {
        (raw["peers"]?.array ?? []).compactMap { peer in peer.id.map { PeerReference(id: $0, name: peer["name"]?.string) } }
    }
    // As the server counts them, or by the list if it does not. Nil when unknown.
    public var peerCount: Int? { raw["peers_count"]?.int ?? allPeerIDs?.count }
    public var resourceCount: Int? { raw["resources_count"]?.int ?? raw["resources"].flatMap { _ in resources?.count } }
    /// Nil when unknown.
    public var peerIDs: [String]? { raw["peers"]?.list(\.id) }
    /// Nil also when the group may have members that the answer does not show.
    public var allPeerIDs: [String]? { RequestShape.peerIDs(ofGroup: raw) }
    public var resources: [Resource]? { JSONValue.optionalList(raw["resources"], Resource.init) }
}
