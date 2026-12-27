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
        public var ports: [String] { raw["ports"]?.strings ?? [] }
        public var sourceGroupIDs: [String] { raw["sources"]?.array?.compactMap(\.id) ?? [] }
        public var destinationGroupIDs: [String] { raw["destinations"]?.array?.compactMap(\.id) ?? [] }
        public var sourceResource: Resource? { raw["sourceResource"].flatMap(Resource.init) }
        public var destinationResource: Resource? { raw["destinationResource"].flatMap(Resource.init) }

        public var portRanges: [PortRange] {
            raw["port_ranges"]?.array?.compactMap { range in
                guard let start = range["start"]?.int, let end = range["end"]?.int else { return nil }
                return PortRange(start: start, end: end)
            } ?? []
        }

        /// NetBird SSH system users per source group ID. An empty list means any user, so a map
        /// that cannot be read completely is nil rather than partly filled.
        public var authorizedGroups: [String: [String]]? {
            guard let groups = raw["authorized_groups"]?.object else { return nil }
            var result: [String: [String]] = [:]
            for (groupID, value) in groups {
                guard let entries = value.array else { return nil }
                let users = entries.compactMap(\.string)
                guard users.count == entries.count else { return nil }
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
    public var postureCheckIDs: [String] { raw["source_posture_checks"]?.strings ?? [] }

    public var rules: [Rule] {
        raw["rules"]?.array?.compactMap { $0.object == nil ? nil : Rule(raw: $0) } ?? []
    }
}
