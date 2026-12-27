public struct PortRange: Hashable, Sendable {
    public let start: Int
    public let end: Int

    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }
}

public struct Policy: RawModel {
    public struct Rule: Sendable {
        public let raw: JSONValue

        public var isEnabled: Bool? { raw["enabled"]?.bool }
        public var action: String? { raw["action"]?.string }
        public var isBidirectional: Bool? { raw["bidirectional"]?.bool }
        public var protocolName: String? { raw["protocol"]?.string }
        // Nil means unreadable, never empty: a rule without ports allows all of them.
        public var ports: [String]? { JSONValue.optionalList(raw["ports"], \.string) }
        public var sourceGroupIDs: [String]? { JSONValue.optionalList(raw["sources"], \.id) }
        public var destinationGroupIDs: [String]? { JSONValue.optionalList(raw["destinations"], \.id) }
        public var sourceResource: Resource? { raw["sourceResource"].flatMap(Resource.init) }
        public var destinationResource: Resource? { raw["destinationResource"].flatMap(Resource.init) }

        public var portRanges: [PortRange]? {
            JSONValue.optionalList(raw["port_ranges"]) { range in
                guard let start = range["start"]?.int, let end = range["end"]?.int else { return nil }
                return PortRange(start: start, end: end)
            }
        }

        /// NetBird SSH system users per source group ID. An empty map means full access and an
        /// empty user list means any user, so nil stands for a map that cannot be read.
        public var authorizedGroups: [String: [String]]? {
            guard let value = raw["authorized_groups"], value != .null else { return [:] }
            guard let groups = value.object else { return nil }
            var result: [String: [String]] = [:]
            for (groupID, entry) in groups {
                guard let users = entry.strings else { return nil }
                result[groupID] = users
            }
            return result
        }
    }

    public let id: String
    public let raw: JSONValue

    public init?(raw: JSONValue) {
        guard let id = raw.id else { return nil }
        self.id = id
        self.raw = raw
    }

    public var name: String? { raw["name"]?.string }
    public var description: String? { raw["description"]?.string }
    public var isEnabled: Bool? { raw["enabled"]?.bool }
    public var postureCheckIDs: [String]? { JSONValue.optionalList(raw["source_posture_checks"], \.string) }

    public var rules: [Rule]? {
        // Every policy has rules, so null is as unknown as a missing field.
        guard let value = raw["rules"], value != .null else { return nil }
        return value.list { $0.object == nil ? nil : Rule(raw: $0) }
    }
}
