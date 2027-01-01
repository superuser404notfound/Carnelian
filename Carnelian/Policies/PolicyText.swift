import Foundation
import NetBirdKit

/// One end of a policy, as far as the server shows it.
struct PolicySide: Equatable {
    struct Member: Identifiable, Equatable {
        enum Kind: Equatable {
            case group, peer
            /// The server's word for it.
            case resource(String?)
        }

        let id: String
        /// The ID stands in for a name the app does not know.
        let name: String
        let kind: Kind
        /// There is a page to open.
        let isListed: Bool
    }

    let members: [Member]
    /// False if there can be more.
    let isReadable: Bool
    /// In all its groups together. Nil if the app cannot tell, and for a single resource.
    let peerCount: Int?
    /// Network resources in all its groups together. Nil if the app cannot tell.
    let resourceCount: Int?

    var namesNobody: Bool { isReadable && members.isEmpty }
}

/// What the app knows about the groups and peers that policies name.
struct PolicyNames {
    enum End: CaseIterable {
        case source, destination

        var groups: String { self == .source ? "sources" : "destinations" }
        var resource: String { self == .source ? "sourceResource" : "destinationResource" }
    }

    /// Whether the device in use is on one of the sides.
    enum OwnDevice {
        case isIn, isNotIn, unknown
    }

    private let groups: [NetBirdGroup.ID: NetBirdGroup]
    private let peers: [Peer.ID: Peer]

    init(groups: ModelList<NetBirdGroup>?, peers: ModelList<Peer>?) {
        self.groups = Dictionary((groups?.items ?? []).map { ($0.id, $0) }) { first, _ in first }
        self.peers = Dictionary((peers?.items ?? []).map { ($0.id, $0) }) { first, _ in first }
    }

    // MARK: Sides

    /// Of all the rules together.
    func side(_ rules: [Policy.Rule], _ end: End) -> PolicySide {
        var members: [PolicySide.Member] = [], counts: [Int?] = [], peerIDs: Set<Peer.ID>? = [], isReadable = true
        var resourceCounts: [Int?] = [], resourceIDs: Set<String>? = []
        func add(_ member: PolicySide.Member) -> Bool {
            guard !members.contains(where: { $0.id == member.id }) else { return false }
            members.append(member)
            return true
        }
        for rule in rules {
            let ids = end == .source ? rule.sourceGroupIDs : rule.destinationGroupIDs
            if ids == nil || rule.raw[end.groups] == nil && rule.raw[end.resource] == nil { isReadable = false }
            for entry in Self.entries(rule.raw[end.groups]) {
                guard let id = Self.text(entry["id"]) else { continue }
                let known = groups[id]
                guard add(PolicySide.Member(id: id, name: known?.displayName ?? Self.text(entry["name"]) ?? id, kind: .group, isListed: known != nil)) else { continue }
                counts.append(known?.peerCount ?? Self.number(entry["peers_count"]))
                peerIDs = known?.allPeerIDs.flatMap { peerIDs?.union($0) }
                resourceCounts.append(known?.resourceCount ?? Self.number(entry["resources_count"]))
                resourceIDs = known?.resources.flatMap { resourceIDs?.union($0.map(\.id)) }
            }
            guard let raw = rule.raw[end.resource], raw != .null else { continue }
            guard let resource = end == .source ? rule.sourceResource : rule.destinationResource else {
                isReadable = false
                continue
            }
            let peer = resource.type == "peer" ? peers[resource.id] : nil
            _ = add(PolicySide.Member(
                id: resource.id, name: peer?.displayName ?? resource.id, kind: resource.type == "peer" ? .peer : .resource(resource.type), isListed: peer != nil
            ))
        }
        // A peer can be in two of the groups, so their numbers cannot be added.
        let count = counts.isEmpty ? nil : counts.count == 1 ? counts[0] : peerIDs?.count
        let resourceCount = resourceCounts.isEmpty ? nil : resourceCounts.count == 1 ? resourceCounts[0] : resourceIDs?.count
        return PolicySide(members: members.sorted { $0.name.isListed(before: $1.name) ?? ($0.id < $1.id) }, isReadable: isReadable, peerCount: count, resourceCount: resourceCount)
    }

    private static func entries(_ value: JSONValue?) -> [JSONValue] { if case .array(let entries)? = value { entries } else { [] } }
    private static func text(_ value: JSONValue?) -> String? { if case .string(let text)? = value, !text.isEmpty { text } else { nil } }
    private static func number(_ value: JSONValue?) -> Int? { if case .int(let number)? = value { Int(exactly: number) } else { nil } }

    // MARK: This device

    /// `isCurrent` is false if the peers or groups are not from right now.
    func ownDevice(in rules: [Policy.Rule], list: ModelList<Peer>?, isCurrent: Bool, ownAddresses: Set<String>) -> OwnDevice {
        // With nobody on one side it does nothing, whoever is on the other. SSH users without a source are another matter, and
        // an old answer does not prove that nobody is there now.
        if isCurrent, rules.count == 1, End.allCases.contains(where: rules[0].isEmpty), rules[0].strangeSSHGroups.isEmpty { return .isNotIn }
        let sides = End.allCases.map { side(rules, $0) }, own = peers.values.filter { PeerQuestions.isThisDevice($0, ownAddresses) }
        let answers = own.flatMap { peer in sides.flatMap(\.members).map { has($0, peer) } }
        if answers.contains(true) { return .isIn }
        // The server can leave source groups out of all rules but the first.
        let isWhole = rules.count == 1 && sides.allSatisfy { $0.isReadable && !$0.members.isEmpty }
        guard isCurrent, isWhole, !answers.contains(nil), let list, list.skipped == 0 else { return .unknown }
        // One without an address could be this device.
        return own.isEmpty && list.items.contains { $0.ip == nil } ? .unknown : .isNotIn
    }

    /// Nil if the app cannot tell.
    private func has(_ member: PolicySide.Member, _ peer: Peer) -> Bool? {
        guard member.kind == .group else { return member.id == peer.id }
        let group = groups[member.id]
        if member.name == NetBirdGroup.nameOfAll || group?.peerIDs?.contains(peer.id) == true || peer.groups?.contains(where: { $0.id == member.id }) == true { return true }
        return group?.allPeerIDs == nil && peer.groups == nil ? nil : false
    }
}

/// Policies in the words of the pages.
enum PolicyText {
    static let knownProtocols = ["all", "icmp", "tcp", "udp", PolicyDraft.sshProtocol]

    static func name(_ policy: Policy) -> String { policy.displayName.withBreakPoints }

    /// A label and its value in one text.
    static func pair(_ label: LocalizedStringResource, _ value: LocalizedStringResource) -> LocalizedStringResource {
        LocalizedStringResource("\(String(localized: label)): \(String(localized: value))", comment: "A label and its value, for example 'Ports: 80, 443'. Write the colon as usual in your language, with a space before it in French and as a wide colon in Chinese and Japanese.")
    }

    // MARK: Traffic

    /// What a rule does with which traffic, in one line.
    static func summary(_ rule: Policy.Rule) -> LocalizedStringResource { pair(effect(rule.action), traffic(rule)) }

    private static func traffic(_ rule: Policy.Rule) -> LocalizedStringResource {
        let name = String(localized: protocolTitle(rule.protocolName))
        guard showsPorts(rule) else { return .finished(name) }
        guard let ports = portTexts(rule) else { return LocalizedStringResource("\(name), ports unknown", comment: "What a policy is for. It stands alone or after 'Allows:' or 'Blocks:'. The placeholder is a protocol. The app could not read the ports. Example: 'TCP, ports unknown'.") }
        let list = ports.map(\.withBreakPoints).joined(separator: ", ")
        switch ports.count {
        case 0: return LocalizedStringResource("\(name), all ports", comment: "What a policy is for. It stands alone or after 'Allows:' or 'Blocks:'. The placeholder is a protocol. Example: 'TCP, all ports'.")
        case 1: return LocalizedStringResource("\(name), port \(list)", comment: "What a policy is for. It stands alone or after 'Allows:' or 'Blocks:'. The placeholders are a protocol and one port or range. Example: 'TCP, port 22'.")
        default: return LocalizedStringResource("\(name), ports \(list)", comment: "What a policy is for. It stands alone or after 'Allows:' or 'Blocks:'. The placeholders are a protocol and several ports or ranges. Example: 'TCP, ports 80, 443'.")
        }
    }

    static func effect(_ action: String?) -> LocalizedStringResource {
        switch action {
        case "accept": LocalizedStringResource("Allows", comment: "What a policy does with traffic: it lets it through. Stands alone as the value next to 'Effect', or before a colon as in 'Allows: TCP, port 22'. A noun such as 'Permission' is fine.")
        case "drop": LocalizedStringResource("Blocks", comment: "What a policy does with traffic: it stops it. Stands alone as the value next to 'Effect', or before a colon as in 'Blocks: TCP, port 22'. A noun is fine.")
        default: asItIs(action)
        }
    }

    static func protocolTitle(_ name: String?) -> LocalizedStringResource {
        switch name {
        case "all": LocalizedStringResource("All protocols", comment: "In place of the protocol of a policy that is for every one.")
        case "icmp": .finished("ICMP")
        case "tcp": .finished("TCP")
        case "udp": .finished("UDP")
        case PolicyDraft.sshProtocol: .finished("NetBird SSH")
        default: asItIs(name)
        }
    }

    private static func asItIs(_ text: String?) -> LocalizedStringResource { text.flatMap { $0.isEmpty ? nil : .finished($0.withBreakPoints) } ?? SetupKey.unknown }

    /// These two have none.
    static func showsPorts(_ rule: Policy.Rule) -> Bool { rule.protocolName != "all" && rule.protocolName != "icmp" }

    /// Single ports and ranges, as a `FieldConflict` has them. Nil if they cannot be read.
    static func portTexts(_ rule: Policy.Rule) -> [String]? {
        guard let single = rule.ports, let ranges = rule.portRanges else { return nil }
        return single + ranges.map { $0.start == $0.end ? "\($0.start)" : "\($0.start)-\($0.end)" }
    }

    static func ports(_ texts: [String]?) -> LocalizedStringResource {
        guard let texts else { return SetupKey.unknown }
        return texts.isEmpty
            ? LocalizedStringResource("All ports", comment: "In place of the ports of a policy that is for every port.")
            : .finished(texts.map(\.withBreakPoints).joined(separator: ", "))
    }

    static func direction(_ isBidirectional: Bool?) -> LocalizedStringResource {
        switch isBidirectional {
        case true?: LocalizedStringResource("Both ways", comment: "Direction of a policy: both sides can start a connection.")
        case false?: LocalizedStringResource("Only from source to destination", comment: "Direction of a policy: only the sources can start a connection.")
        case nil: SetupKey.unknown
        }
    }

    // MARK: Sides

    static func sideTitle(_ end: PolicyNames.End) -> LocalizedStringResource {
        switch end {
        case .source: LocalizedStringResource("Sources", comment: "The side of a policy that may start a connection. Heading and label.")
        case .destination: LocalizedStringResource("Destinations", comment: "The side of a policy that is reached. Heading and label.")
        }
    }

    static func members(_ side: PolicySide) -> LocalizedStringResource {
        side.namesNobody
            ? none
            : side.members.isEmpty ? SetupKey.unknown : .finished(PeerQuestions.names(side.members.map(\.name)))
    }

    /// In place of the members on the page of a policy.
    static func nobody(_ end: PolicyNames.End) -> LocalizedStringResource {
        switch end {
        case .source: LocalizedStringResource("The server names no sources here.", comment: "Sentence on the page of a policy, in place of the list below the heading 'Sources'. The answer of the server has no group, no peer and no resource there.")
        case .destination: LocalizedStringResource("The server names no destinations here.", comment: "Sentence on the page of a policy, in place of the list below the heading 'Destinations'. The answer of the server has no group, no peer and no resource there.")
        }
    }

    /// Nil for a group, the pages say that elsewhere.
    static func kind(_ kind: PolicySide.Member.Kind) -> LocalizedStringResource? {
        switch kind {
        case .group: nil
        case .peer: LocalizedStringResource("Peer", comment: "Kind of a side of a policy. NetBird term, one device. Do not translate.")
        case .resource("exit_node"?): LocalizedStringResource("Exit node", comment: "Kind of a side of a policy. NetBird term. Do not translate.")
        case .resource: LocalizedStringResource("Network resource", comment: "Kind of a side of a policy. NetBird term, something behind a peer. Do not translate.")
        }
    }

    static func fromTo(_ policy: Policy, _ names: PolicyNames) -> LocalizedStringResource {
        let (from, to) = (names.side(policy.rules ?? [], .source), names.side(policy.rules ?? [], .destination))
        let (source, destination) = (String(localized: members(from)), String(localized: members(to)))
        let isBothWays = policy.rules?.contains { $0.isBidirectional != true } == false
        // "None" and "Unknown" are words, not names. Many languages would need another form of them after "from" than after "to".
        guard !from.members.isEmpty, !to.members.isEmpty else {
            return isBothWays
                ? LocalizedStringResource("Sources: \(source). Destinations: \(destination). Both ways.", comment: "On a policy in the list, if both sides can start a connection and at least one side has no names. Each placeholder is one or more names, 'None' or 'Unknown'. Example: 'Sources: None. Destinations: Office. Both ways.'")
                : LocalizedStringResource("Sources: \(source). Destinations: \(destination).", comment: "On a policy in the list, if at least one side has no names. Each placeholder is one or more names, 'None' or 'Unknown'. Example: 'Sources: None. Destinations: Office.'")
        }
        return isBothWays
            ? LocalizedStringResource("Between \(source) and \(destination), both ways", comment: "On a policy in the list, if both sides can start a connection. The placeholders are one or more names of groups, peers or resources. Example: 'Between Office and Servers, both ways'.")
            : LocalizedStringResource("From \(source) to \(destination)", comment: "On a policy in the list. It goes from the sources to the destinations. The placeholders are one or more names of groups, peers or resources. Example: 'From Office to Servers'.")
    }

    // MARK: SSH access

    enum SSHAccess: Equatable {
        case full
        /// By the name of the group. An empty list is any user.
        case limited([Entry])
        /// The server can keep a limit to itself.
        case hidden
        case unreadable
    }

    struct Entry: Equatable {
        let group: String
        let users: [String]
    }

    /// Nil for a rule that is not about SSH.
    static func sshAccess(_ rule: Policy.Rule, _ names: PolicyNames) -> SSHAccess? {
        guard rule.protocolName == PolicyDraft.sshProtocol else { return nil }
        if rule.hidesUser { return .hidden }
        guard let groups = rule.authorizedGroups else { return .unreadable }
        guard !groups.isEmpty else { return .full }
        let sources = names.side([rule], .source).members
        return .limited(groups.map { id, users in Entry(group: sources.first { $0.id == id }?.name ?? names.group(id) ?? id, users: users.sorted()) }
            .sorted { $0.group.isListed(before: $1.group) ?? false })
    }

    /// Below the SSH access on the page of a policy.
    static func note(_ access: SSHAccess, _ rule: Policy.Rule, of policy: Policy) -> LocalizedStringResource? {
        switch access {
        case .full: fullAccessNote(rule, isPolicyOn: policy.isOn)
        case .limited: strangeUsersNote(rule, of: policy)
        // It speaks of groups that are not there then.
        case .hidden, .unreadable: nil
        }
    }

    /// NetBird sets up its SSH server for a policy only on the destinations, whatever the direction. Nil for a rule that lets
    /// nobody in.
    static func fullAccessNote(_ rule: Policy.Rule, isPolicyOn: Bool?) -> LocalizedStringResource? {
        letsIn(rule, isPolicyOn: isPolicyOn) ? fullAccessText : nil
    }

    /// False for a rule that is off or blocks. True if the server does not say whether it is on.
    static func letsIn(_ rule: Policy.Rule, isPolicyOn: Bool?) -> Bool { rule.action == "accept" && rule.isEnabled != false && isPolicyOn != false }

    /// Nil if every group with SSH users is a source, or if the app cannot know it.
    static func strangeUsersNote(_ rule: Policy.Rule, of policy: Policy) -> LocalizedStringResource? {
        // Of several rules the server can leave sources out.
        guard policy.rules?.count == 1, !rule.strangeSSHGroups.isEmpty else { return nil }
        return letsIn(rule, isPolicyOn: policy.isOn)
            ? LocalizedStringResource("At least one of these groups is not a source of this policy. Its users may be able to sign in all the same.", comment: "Note below the groups and users of a policy for SSH.")
            : LocalizedStringResource("At least one of these groups is not a source of this policy.", comment: "Note below the groups and users of a policy for SSH that is off or blocks.")
    }

    static let fullAccessText = LocalizedStringResource("The sources can sign in on the destinations as any user.", comment: "Below 'Full access' on the page of a policy for SSH, in its form and in the question before it is saved.")
    static let fullAccess = LocalizedStringResource("Full access", comment: "SSH access of a policy without a limit to certain users.")

    static func users(_ users: [String]) -> LocalizedStringResource {
        users.isEmpty
            ? LocalizedStringResource("any user", comment: "Stands after the name of a group and a colon, for example 'Servers: any user'. Everybody in the group may sign in by SSH as any user of the target device. Also alone, next to the name of the group.")
            : .finished(users.map(\.withBreakPoints).joined(separator: ", "))
    }

    static func ssh(_ access: SSHAccess) -> LocalizedStringResource {
        switch access {
        case .full: fullAccess
        case .limited(let entries): .finished(entries.map { "\($0.group.withBreakPoints): \(String(localized: users($0.users)))" }.joined(separator: "; "))
        case .hidden: LocalizedStringResource("The answer of the server does not show who may sign in. It can be one user only.", comment: "In place of the SSH access of a policy.")
        case .unreadable: LocalizedStringResource("Carnelian could not read who may sign in.", comment: "In place of the SSH access of a policy.")
        }
    }

    // MARK: Fields

    static let effectTitle = LocalizedStringResource("Effect", comment: "Label on the page of a policy. The value is Allows or Blocks.")
    static let protocolLabel = LocalizedStringResource("Protocol", comment: "Label on the page of a policy, for example TCP.")
    static let portsTitle = LocalizedStringResource("Ports", comment: "Label on the page of a policy.")
    static let directionTitle = LocalizedStringResource("Direction", comment: "Label on the page of a policy.")
    static let sshTitle = PeerEditModel.Field.ssh.title
    static let checksTitle = LocalizedStringResource("Posture checks", comment: "NetBird term, what a device has to fulfil before a policy counts for it. Do not translate.")
    static let stateTitle = LocalizedStringResource("State", comment: "Label of whether a rule of a policy is on or off.")

    /// What is different in `now`, one line for each part. Of a side and of the posture checks only what came and went, all of
    /// it, because a list that is cut short could hide just that. Only a single rule is told part by part.
    static func changes(from was: Policy, to now: Policy, _ names: PolicyNames, checks list: ModelList<PostureCheck>?, withState: Bool = true) -> [LocalizedStringResource] {
        var lines: [LocalizedStringResource] = []
        if withState, was.isOn != now.isOn { lines.append(pair(stateTitle, now.isOn?.title ?? SetupKey.unknown)) }
        if let old = was.rules, let new = now.rules, old.count == 1, new.count == 1 {
            let parts = changes(from: old[0], to: new[0], names)
            lines += parts.isEmpty && RuleAccess(old[0]) != RuleAccess(new[0]) ? [rulesChanged] : parts
        } else if was.rules?.map(RuleAccess.init) != now.rules?.map(RuleAccess.init) || was.rules?.map(\.isEnabled) != now.rules?.map(\.isEnabled) {
            lines.append(rulesChanged)
        }
        let (old, new) = (was.postureCheckIDs, now.postureCheckIDs)
        if let old, let new {
            lines += cameAndWent(checksTitle, new: checkNames(Set(new).subtracting(old), list), gone: checkNames(Set(old).subtracting(new), list))
        } else if old != new {
            lines.append(pair(checksTitle, SetupKey.unknown))
        }
        return lines
    }

    private static func changes(from was: Policy.Rule, to now: Policy.Rule, _ names: PolicyNames) -> [LocalizedStringResource] {
        var lines: [LocalizedStringResource] = []
        if was.action != now.action { lines.append(pair(effectTitle, effect(now.action))) }
        if was.protocolName != now.protocolName { lines.append(pair(protocolLabel, protocolTitle(now.protocolName))) }
        if showsPorts(now), !showsPorts(was) || portTexts(was).map(Set.init) != portTexts(now).map(Set.init) { lines.append(pair(portsTitle, ports(portTexts(now)))) }
        if was.isBidirectional != now.isBidirectional { lines.append(pair(directionTitle, direction(now.isBidirectional))) }
        for end in PolicyNames.End.allCases {
            let old = names.side([was], end), new = names.side([now], end)
            let came = new.members.filter { member in !old.members.contains { $0.id == member.id } }.map(\.name)
            let gone = old.members.filter { member in !new.members.contains { $0.id == member.id } }.map(\.name)
            // Who is not in a side that could not be read in full may be there all the same.
            lines += cameAndWent(sideTitle(end), new: old.isReadable ? came : [], gone: new.isReadable ? gone : [])
            if !new.isReadable, !gone.isEmpty || old.isReadable { lines.append(pair(sideTitle(end), SetupKey.unknown)) }
            if !old.isReadable, new.isReadable { lines.append(pair(sideTitle(end), all(new.members.map(\.name)))) }
        }
        if let access = sshAccess(now, names), access != sshAccess(was, names) || was.authorizedGroups?.mapValues(Set.init) != now.authorizedGroups?.mapValues(Set.init) {
            lines.append(pair(sshTitle, ssh(access)))
        }
        return lines
    }

    private static func cameAndWent(_ title: LocalizedStringResource, new: [String], gone: [String]) -> [LocalizedStringResource] {
        func names(_ names: [String]) -> LocalizedStringResource { .finished(names.map(\.withBreakPoints).joined(separator: ", ")) }
        let title = String(localized: title)
        return (new.isEmpty ? [] : [pair(LocalizedStringResource("\(title), added", comment: "Label of what was added to a part of a policy. The placeholder is the part, always one of 'Sources', 'Destinations' and 'Posture checks'. Names follow after a colon, for example 'Sources, added: Office, Servers'. Another order such as 'Added: Sources' is fine, then two colons follow each other."), names(new))])
            + (gone.isEmpty ? [] : [pair(LocalizedStringResource("\(title), removed", comment: "Label of what was taken from a part of a policy. The placeholder is the part, always one of 'Sources', 'Destinations' and 'Posture checks'. Names follow after a colon, for example 'Sources, removed: Office, Servers'. Another order such as 'Removed: Sources' is fine, then two colons follow each other."), names(gone))])
    }

    private static let rulesChanged = LocalizedStringResource("One or more of its rules have changed.", comment: "Below 'This is different now:'. 'Its' is a policy with several rules, and the app cannot say exactly what is different.")
    static let different = LocalizedStringResource("This is different now:", comment: "Sentence after somebody else changed a policy. 'This' is what follows: one line for each part that changed, with its new value or what was added and removed. Example of a line: 'Ports: 443'.")

    // MARK: One field

    static let nameTitle = LocalizedStringResource("Name", comment: "Label of the field with the name of a server, a peer, a group, a policy, a setup key, a service user or an access token. The name of a person has a text of its own.")
    static let descriptionTitle = LocalizedStringResource("Description", comment: "Label of the field with the description of a policy.")

    /// `field` is the server's name for it, as in a `FieldConflict`.
    static func title(ofField field: String) -> LocalizedStringResource {
        switch field {
        case "name": nameTitle
        case "description": descriptionTitle
        case "enabled": stateTitle
        case "action": effectTitle
        case "protocol": protocolLabel
        case "ports": portsTitle
        case "bidirectional": directionTitle
        case "sources": sideTitle(.source)
        case "destinations": sideTitle(.destination)
        case "source_posture_checks": checksTitle
        case "authorized_groups": sshTitle
        default: .finished(field.withBreakPoints)
        }
    }

    private static func all(_ names: [String]) -> LocalizedStringResource { names.isEmpty ? none : .finished(names.map(\.withBreakPoints).joined(separator: ", ")) }

    /// All of it, for a policy with one rule. A list that is cut short could hide the difference.
    static func value(ofField field: String, _ policy: Policy, _ names: PolicyNames, checks list: ModelList<PostureCheck>?) -> LocalizedStringResource {
        func text(_ text: String?) -> LocalizedStringResource { text.map { all($0.isEmpty ? [] : [$0]) } ?? SetupKey.unknown }
        switch field {
        case "name": return text(policy.name)
        case "description": return policy.description?.isEmpty == true ? noDescription : text(policy.description)
        case "enabled": return policy.isOn?.title ?? SetupKey.unknown
        case "source_posture_checks": return checks(policy, list).map(all) ?? SetupKey.unknown
        default: break
        }
        guard let rule = policy.rules?.first else { return SetupKey.unknown }
        switch field {
        case "action": return effect(rule.action)
        case "protocol": return protocolTitle(rule.protocolName)
        case "ports": return ports(portTexts(rule)?.sorted { $0.isListed(before: $1) ?? false })
        case "bidirectional": return direction(rule.isBidirectional)
        case "sources": return all(names.side([rule], .source).members.map(\.name))
        case "destinations": return all(names.side([rule], .destination).members.map(\.name))
        case "authorized_groups": return sshAccess(rule, names).map(ssh) ?? SetupKey.unknown
        default: return SetupKey.unknown
        }
    }

    /// The protocol with what belongs to it.
    static func trafficWithUsers(_ policy: Policy, _ names: PolicyNames) -> LocalizedStringResource {
        guard let rule = policy.rules?.first else { return SetupKey.unknown }
        return switch sshAccess(rule, names) {
        case nil: traffic(rule)
        case .full?: LocalizedStringResource("\(String(localized: protocolTitle(rule.protocolName))), full access", comment: "What a policy is for. The placeholder is the protocol NetBird SSH. Everybody may sign in as any user. Example: 'NetBird SSH, full access'.")
        case let access?: pair(protocolTitle(rule.protocolName), ssh(access))
        }
    }

    // MARK: Posture checks

    /// By name, the ID stands in for one that is not in the list. Nil if the server did not send them.
    static func checks(_ policy: Policy, _ list: ModelList<PostureCheck>?) -> [String]? {
        guard policy.raw["source_posture_checks"] != nil, let ids = policy.postureCheckIDs else { return nil }
        return checkNames(Set(ids), list)
    }

    private static func checkNames(_ ids: Set<String>, _ list: ModelList<PostureCheck>?) -> [String] {
        let known = Dictionary((list?.items ?? []).map { ($0.id, $0.name) }) { first, _ in first }
        return ids.map { id in known[id].flatMap(\.self).flatMap { $0.isEmpty ? nil : $0 } ?? id }.sorted { $0.isListed(before: $1) ?? false }
    }

    static let none = LocalizedStringResource("None", comment: "Stands in place of a list that is empty: the auto-assigned groups of a user or a setup key, or the posture checks, sources or destinations of a policy. These can have different genders, so a neutral form is fine.")
    private static let noDescription = LocalizedStringResource("No description", comment: "In place of the description of a policy that has none. It stands alone, or after 'Description:'.")

    // MARK: Limits

    static func reason(_ limit: PolicyLimit) -> LocalizedStringResource {
        switch limit {
        case .severalRules: LocalizedStringResource("It has several rules. The server can leave source groups out of the later ones in its answer, and saving would take these groups out of the policy.", comment: "Why the app cannot change a policy. 'It' is the policy, 'the later ones' are the rules.")
        case .hiddenUser: LocalizedStringResource("It gives SSH access and has a single peer as its source. Such access can be temporary and for one user only. The server does not show that limit, and saving would remove it.", comment: "Why the app cannot change a policy. The first 'it' is the policy, the last one is the limit.")
        case .unknownProtocol(let name): LocalizedStringResource("Carnelian does not know the protocol “\(name.withBreakPoints)”. The policy can have limits that the server does not show, and saving would remove them.", comment: "Why the app cannot change a policy. The placeholder is the server's word for the protocol.")
        case .strangeSSHUsers(mayLetIn: false): LocalizedStringResource("It has SSH users for a group that is not one of its sources. Saving would remove them.", comment: "Why the app cannot change a policy that is off or blocks. 'It' is the policy, 'them' are the SSH users.")
        case .strangeSSHUsers(mayLetIn: true): LocalizedStringResource("It has SSH users for a group that is not one of its sources. They may be able to sign in all the same. Saving would remove them.", comment: "Why the app cannot change a policy. 'It' is the policy, 'they' are the SSH users.")
        case .emptySide: LocalizedStringResource("It has no sources or no destinations. Carnelian can only save a policy that has both.", comment: "Sentences on the page of a policy: why the app cannot change it. 'It' is the policy.")
        case .unreadable: LocalizedStringResource("The server did not send everything about it, or sent something that Carnelian cannot read.", comment: "Why the app cannot change a policy. 'It' is the policy.")
        }
    }
}

extension PolicyNames {
    func group(_ id: NetBirdGroup.ID) -> String? { groups[id]?.displayName }
}

extension PolicyDraft {
    /// As the server would show it, for the texts that are made from a policy.
    func shown(id: String, groupName: (NetBirdGroup.ID) -> String) -> Policy {
        func texts(_ texts: some Sequence<String>) -> JSONValue { .array(texts.map(JSONValue.string)) }
        var rule: [String: JSONValue] = [
            "enabled": .bool(isEnabled), "action": .string(action), "protocol": .string(protocolName), "bidirectional": .bool(isBidirectional),
            "ports": texts(PolicyDraft.portTexts(ports)),
        ]
        for (end, side) in [(PolicyNames.End.source, source), (.destination, destination)] {
            switch side {
            case .groups(let ids): rule[end.groups] = .array(ids.sorted().map { .object(["id": .string($0), "name": .string(groupName($0))]) })
            case .resource(let id, let type): rule[end.resource] = .object(["id": .string(id), "type": .string(type)])
            }
        }
        if case .limited(let users) = ssh { rule["authorized_groups"] = .object(users.mapValues(texts)) }
        let policy: [String: JSONValue] = [
            "id": .string(id.isEmpty ? "new" : id), "name": .string(name), "description": .string(description), "enabled": .bool(isEnabled),
            "source_posture_checks": texts(postureCheckIDs.sorted()), "rules": .array([.object(rule)]),
        ]
        guard let shown = Policy(raw: .object(policy)) else { preconditionFailure("It has an ID") }
        return shown
    }

    private static func portTexts(_ ports: [PortRange]) -> [String] { ports.map { PortsText.text([$0]) } }
}

/// What a rule is for, without what can differ in two answers about the same rule: its ID, names, and how many peers a group has.
/// What cannot be read stays as the server sent it.
private struct RuleAccess: Equatable {
    private let action, protocolName: String?
    private let isBidirectional: Bool?
    private let ports: Set<String>?
    private let groups: [Set<String>?]
    private let resources: [Resource?]
    private let users: [String: Set<String>]?
    private let unread: [JSONValue?]

    init(_ rule: Policy.Rule) {
        (action, protocolName, isBidirectional) = (rule.action, rule.protocolName, rule.isBidirectional)
        ports = PolicyText.portTexts(rule).map(Set.init)
        groups = [rule.sourceGroupIDs, rule.destinationGroupIDs].map { $0.map(Set.init) }
        resources = [rule.sourceResource, rule.destinationResource]
        users = rule.authorizedGroups?.mapValues(Set.init)
        let parts: [(name: String, isRead: Bool)] = [
            ("action", action != nil), ("protocol", protocolName != nil), ("bidirectional", isBidirectional != nil), ("ports", ports != nil), ("port_ranges", ports != nil),
            ("sources", groups[0] != nil), ("destinations", groups[1] != nil), ("sourceResource", resources[0] != nil), ("destinationResource", resources[1] != nil),
            ("authorized_groups", users != nil),
        ]
        unread = parts.map { $0.isRead ? nil : Self.withoutNumbers(rule.raw[$0.name]) }
    }

    /// Of a list of groups only the IDs, and null is as good as nothing.
    private static func withoutNumbers(_ value: JSONValue?) -> JSONValue? {
        guard case .array(let entries)? = value else { return value == .null ? nil : value }
        return .array(entries.map { entry in
            guard case .object = entry, let id = entry["id"] else { return entry }
            return id
        })
    }
}
