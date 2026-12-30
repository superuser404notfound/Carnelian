/// What a form holds. One rule, as the dashboard writes it.
public struct PolicyDraft: Equatable, Sendable {
    public enum Side: Equatable, Sendable {
        case groups(Set<String>)
        /// A peer, a network resource or an exit node. The type is the server's word for it.
        case resource(id: String, type: String)
    }

    public enum SSHAccess: Equatable, Sendable {
        case full
        /// System users per source group ID. An empty list lets the group in as any user.
        case limited([String: [String]])
    }

    public enum Problem: Hashable, Sendable {
        case noName, noSource, noDestination
        /// Outside 1 to 65535. The server would wrap the end of a range around.
        case badPort
        /// Starts after its end. The server would take it.
        case badRange
        /// Limited SSH access where a source group has no entry, or nothing at all, which would be full access.
        case noSSHGroup
        /// SSH access needs groups as the source, see `init(_:)`.
        case sshNeedsGroups
    }

    public static let sshProtocol = "netbird-ssh"
    /// What a policy for one of these allows is all in the server's answer. `netbird-vnc` for example is bound to a user
    /// and a session, and neither is shown.
    private static let knownProtocols: Set<String> = ["all", "icmp", "tcp", "udp", sshProtocol]

    public var name, description: String
    /// Policy and rule both. If one of them is off, nothing is allowed.
    public var isEnabled: Bool
    public var isBidirectional: Bool
    public var protocolName, action: String
    /// A single port has the same start and end. Empty is every port. Not sent for `all` and `icmp`.
    /// A policy that becomes an SSH policy gets port 22, whatever stands here.
    public var ports: [PortRange]
    public var source, destination: Side
    /// Counts only for SSH. Entries of groups that are not a source are not sent.
    public var ssh: SSHAccess
    public var postureCheckIDs: Set<String>

    /// A new one.
    public init() {
        (name, description) = ("", "")
        (isEnabled, isBidirectional) = (true, true)
        (protocolName, action) = ("all", "accept")
        ports = []
        (source, destination) = (.groups([]), .groups([]))
        ssh = .full
        postureCheckIDs = []
    }

    /// Nil if the app cannot represent it safely, then it must not be written either:
    /// - It has several rules. The server stores only the first and can leave groups out of the others in its answer.
    /// - A side is empty or unreadable, or anything else that a change has to send back is.
    /// - It can have a limit that the server does not show and that every change would remove. Temporary SSH access is for
    ///   one user and has a peer as its source. Protocols the app does not know can have one too.
    /// - SSH users belong to something else than a source group. They do let people in, but no form shows them.
    public init?(_ policy: Policy) {
        guard let name = policy.name, let description = policy.description, let isPolicyOn = policy.isEnabled,
              // Null is none. Missing is unknown, and without its checks a policy is open.
              policy.raw["source_posture_checks"] != nil, let checks = policy.postureCheckIDs,
              let rules = policy.rules, rules.count == 1, let rule = rules.first,
              let isRuleOn = rule.isEnabled, let action = rule.action,
              let protocolName = rule.protocolName, Self.knownProtocols.contains(protocolName),
              let isBidirectional = rule.isBidirectional,
              let ports = Self.ports(of: rule),
              let source = Self.side(groups: rule.raw["sources"], resource: rule.raw["sourceResource"]),
              let destination = Self.side(groups: rule.raw["destinations"], resource: rule.raw["destinationResource"]),
              let users = rule.authorizedGroups
        else { return nil }
        if protocolName == Self.sshProtocol, case .resource = source { return nil }
        guard users.isEmpty || protocolName == Self.sshProtocol, source.groupIDs.isSuperset(of: users.keys) else { return nil }

        (self.name, self.description) = (name, description)
        isEnabled = isPolicyOn && isRuleOn
        self.isBidirectional = isBidirectional
        (self.protocolName, self.action) = (protocolName, action)
        self.ports = ports
        (self.source, self.destination) = (source, destination)
        ssh = users.isEmpty ? .full : .limited(users)
        postureCheckIDs = Set(checks)
    }

    /// Nil also for an empty side. The server shows null for a rule with nobody in it.
    private static func side(groups: JSONValue?, resource: JSONValue?) -> Side? {
        guard let resource, resource != .null else {
            guard let ids = groups?.list(\.id), !ids.isEmpty else { return nil }
            return .groups(Set(ids))
        }
        guard groups?.array?.isEmpty ?? (groups == nil), let resource = Resource(raw: resource), let type = resource.type
        else { return nil }
        return .resource(id: resource.id, type: type)
    }

    private static func ports(of rule: Policy.Rule) -> [PortRange]? {
        guard let texts = rule.ports, let ranges = rule.portRanges, texts.isEmpty || ranges.isEmpty else { return nil }
        let single = texts.compactMap { Int($0) }
        guard single.count == texts.count else { return nil }
        return single.map { PortRange(start: $0, end: $0) } + ranges
    }

    /// Empty when it can be sent.
    public var problems: Set<Problem> {
        var problems: Set<Problem> = []
        if name.allSatisfy(\.isWhitespace) { problems.insert(.noName) }
        if Self.isEmpty(source) { problems.insert(.noSource) }
        if Self.isEmpty(destination) { problems.insert(.noDestination) }
        let sent = sent
        for range in sent.ports {
            if !(1...65_535).contains(range.start) || !(1...65_535).contains(range.end) { problems.insert(.badPort) }
            if range.start > range.end { problems.insert(.badRange) }
        }
        if protocolName == Self.sshProtocol, case .resource = source {
            problems.insert(.sshNeedsGroups)
        } else if case .limited(let users) = sent.ssh, users.isEmpty || !source.groupIDs.isSubset(of: users.keys) {
            problems.insert(.noSSHGroup)
        }
        return problems
    }

    private static func isEmpty(_ side: Side) -> Bool {
        switch side {
        case .groups(let ids): ids.isEmpty
        case .resource(let id, let type): id.isEmpty || type.isEmpty
        }
    }

    // MARK: - Sending

    /// Without what does not count for this protocol, and without the SSH users of groups that are no source.
    var sent: PolicyDraft {
        var draft = self
        if ["all", "icmp"].contains(protocolName) { draft.ports = [] }
        if protocolName != Self.sshProtocol {
            draft.ssh = .full
        } else if case .limited(let users) = ssh {
            draft.ssh = .limited(users.filter { source.groupIDs.contains($0.key) })
        }
        return draft
    }

    /// `sent`, for a policy that was no SSH policy before. The dashboard always sends this port.
    var sentAsNew: PolicyDraft {
        var draft = sent
        if protocolName == Self.sshProtocol { draft.ports = [PortRange(start: 22, end: 22)] }
        return draft
    }

    var groupIDs: Set<String> { source.groupIDs.union(destination.groupIDs) }

    func isSame(as other: PolicyDraft) -> Bool {
        PolicyField.changed(from: self, to: other).isEmpty
    }

    /// Puts the fields on a policy in the shape of a request. Everything else in it stays.
    func body(changing fields: some Sequence<PolicyField>, in request: JSONValue = .object([:])) -> JSONValue {
        var policy = request.object ?? [:]
        var rule = policy["rules"]?.array?.first?.object ?? [:]
        for field in fields {
            let name = field.rawValue
            let value = field.value(in: self)
            switch field {
            case .name, .description, .enabled:
                policy[name] = value
                rule[name] = value
            case .postureChecks: policy[name] = value
            case .action, .protocolName, .bidirectional: rule[name] = value
            case .ports: Self.put(ports, in: &rule)
            case .sources: Self.put(value, in: &rule, groups: name, resource: "sourceResource")
            case .destinations: Self.put(value, in: &rule, groups: name, resource: "destinationResource")
            case .ssh: rule[name] = value == .null ? nil : value
            }
        }
        policy["rules"] = .array([.object(rule)])
        return .object(policy)
    }

    /// The server refuses both kinds in one rule.
    private static func put(_ ports: [PortRange], in rule: inout [String: JSONValue]) {
        (rule["ports"], rule["port_ranges"]) = (nil, nil)
        guard !ports.isEmpty else { return }
        let ports = PolicyField.sorted(ports)
        if ports.allSatisfy({ $0.start == $0.end }) {
            rule["ports"] = .array(ports.map { .string(String($0.start)) })
        } else {
            rule["port_ranges"] = .array(ports.map { .object(["start": .int(Int64($0.start)), "end": .int(Int64($0.end))]) })
        }
    }

    private static func put(_ side: JSONValue, in rule: inout [String: JSONValue], groups: String, resource: String) {
        (rule[groups], rule[resource]) = side.object == nil ? (side, nil) : (nil, side)
    }
}

extension PolicyDraft.Side {
    var groupIDs: Set<String> {
        if case .groups(let ids) = self { ids } else { [] }
    }
}

/// What can change on its own, with the server's name for it.
enum PolicyField: String, CaseIterable {
    case name, description, enabled, action, bidirectional, ports, sources, destinations
    case postureChecks = "source_posture_checks"
    case protocolName = "protocol"
    case ssh = "authorized_groups"

    /// Who and what a policy is about.
    static let reach: Set<PolicyField> = [.sources, .destinations, .ports, .protocolName, .bidirectional, .ssh]
    /// What it does with them.
    static let effect: Set<PolicyField> = [.action, .postureChecks, .enabled]

    static func changed(from one: PolicyDraft, to other: PolicyDraft) -> Set<PolicyField> {
        Set(allCases.filter { $0.value(in: one) != $0.value(in: other) })
    }

    /// Sorted, so two drafts that mean the same have the same value.
    func value(in draft: PolicyDraft) -> JSONValue {
        switch self {
        case .name: .string(draft.name)
        case .description: .string(draft.description)
        case .enabled: .bool(draft.isEnabled)
        case .action: .string(draft.action)
        case .protocolName: .string(draft.protocolName)
        case .bidirectional: .bool(draft.isBidirectional)
        case .ports: .array(Self.sorted(draft.ports).map { .string($0.start == $0.end ? "\($0.start)" : "\($0.start)-\($0.end)") })
        case .sources: Self.value(of: draft.source)
        case .destinations: Self.value(of: draft.destination)
        case .postureChecks: Self.sorted(draft.postureCheckIDs)
        case .ssh:
            switch draft.ssh {
            case .full: .null
            case .limited(let users): .object(users.mapValues { Self.sorted(Set($0)) })
            }
        }
    }

    func copy(from one: PolicyDraft, to other: inout PolicyDraft) {
        switch self {
        case .name: other.name = one.name
        case .description: other.description = one.description
        case .enabled: other.isEnabled = one.isEnabled
        case .action: other.action = one.action
        case .protocolName: other.protocolName = one.protocolName
        case .bidirectional: other.isBidirectional = one.isBidirectional
        case .ports: other.ports = one.ports
        case .sources: other.source = one.source
        case .destinations: other.destination = one.destination
        case .postureChecks: other.postureCheckIDs = one.postureCheckIDs
        case .ssh: other.ssh = one.ssh
        }
    }

    static func sorted(_ ports: [PortRange]) -> [PortRange] {
        Set(ports).sorted { ($0.start, $0.end) < ($1.start, $1.end) }
    }

    private static func sorted(_ texts: Set<String>) -> JSONValue {
        .array(texts.sorted().map(JSONValue.string))
    }

    private static func value(of side: PolicyDraft.Side) -> JSONValue {
        switch side {
        case .groups(let ids): sorted(ids)
        case .resource(let id, let type): .object(["id": .string(id), "type": .string(type)])
        }
    }
}

/// The user's changes on top of what the server has now, field by field.
///
/// Most fields say who gets in only together. Merged one by one, two harmless changes could open more than either
/// person wanted, so then the user is asked about a field that only the other person changed.
struct PolicyMerge {
    let merged: PolicyDraft
    /// `mine` can be what the user started with.
    let conflicts: [FieldConflict]

    /// `start` is what the user began with, `mine` what they want, `now` what the server has. All as they are sent.
    init(start: PolicyDraft, mine: PolicyDraft, now: PolicyDraft) {
        func taking(_ fields: Set<PolicyField>) -> PolicyDraft {
            var draft = now
            for field in fields { field.copy(from: mine, to: &draft) }
            return draft.sent
        }

        let changes = PolicyField.changed(from: start, to: mine), theirs = PolicyField.changed(from: start, to: now)
        var fields = changes
        // Another source for a rule that was to block it, and now lets it in. Or the other way round.
        if !changes.isDisjoint(with: PolicyField.reach) { fields.formUnion(theirs.intersection(PolicyField.effect)) }
        if !changes.isDisjoint(with: PolicyField.effect) { fields.formUnion(theirs.intersection(PolicyField.reach)) }
        // Ports and SSH users belong to their protocol.
        let access: Set<PolicyField> = [.protocolName, .ports, .ssh]
        if !fields.isDisjoint(with: access), changes.union(theirs).contains(.protocolName) { fields.formUnion(access) }
        // For example a new source group here, and limited SSH access without it there.
        if !taking(fields).problems.isDisjoint(with: [.noSSHGroup, .sshNeedsGroups]) {
            fields.formUnion(access.union([.sources]))
        }

        merged = taking(fields)
        let open = fields.intersection(theirs).intersection(PolicyField.changed(from: now, to: mine))
        conflicts = Self.conflicts(in: open, mine: mine, now: now)
    }

    static func conflicts(in fields: Set<PolicyField>, mine: PolicyDraft, now: PolicyDraft) -> [FieldConflict] {
        fields.map { FieldConflict(field: $0.rawValue, mine: $0.value(in: mine), theirs: $0.value(in: now)) }
            .sorted { $0.field < $1.field }
    }
}
