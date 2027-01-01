import Foundation
import NetBirdKit

/// The questions before a policy is switched, deleted or saved.
enum PolicyQuestions {
    enum Act: Equatable {
        case switchOn, switchOff, delete
    }

    /// What the app knows right before it asks.
    struct Facts {
        var names: PolicyNames
        var ownDevice: PolicyNames.OwnDevice
        /// False if the policies, groups or peers could not be loaded again.
        var isCurrent: Bool
        /// The same for the policies alone.
        var isPolicyCurrent: Bool
        /// What somebody else changed since the user saw the policy. Nil if nobody did.
        var changes: [LocalizedStringResource]?
    }

    static func ask(_ act: Act, _ policy: Policy, _ facts: Facts, perform: @escaping () async -> Void) -> ChangeWarning {
        let effects = Effects(act, policy, isCurrent: facts.isPolicyCurrent), isIdle = act == .delete && facts.isPolicyCurrent && policy.isOn == false
        var sentences = changes(act, facts)
        if isIdle {
            sentences.append(LocalizedStringResource("This policy is off, so deleting it changes nothing for the traffic.", comment: "In the question before a policy is deleted."))
        } else {
            sentences += effects.sentences(act) + sides(policy, facts.names)
            if !facts.isCurrent {
                sentences.append(outdated)
            }
            if effects.canCutOff, facts.ownDevice == .unknown { sentences.append(unknownDevice) }
        }
        if act == .delete { sentences.append(LocalizedStringResource("This cannot be undone.", comment: "Last sentence of the question before a policy is deleted.")) }
        return ChangeWarning(
            title: title(act, policy), consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: !isIdle && effects.canCutOff && facts.ownDevice == .isIn ? lockout : nil, actionTitle: actionTitle(act), perform: perform
        )
    }

    private static func title(_ act: Act, _ policy: Policy) -> LocalizedStringResource {
        let name = PolicyText.name(policy)
        return switch act {
        case .switchOn: LocalizedStringResource("Switch on the policy “\(name)”?", comment: "Title of a question. The placeholder is the name of a policy.")
        case .switchOff: LocalizedStringResource("Switch off the policy “\(name)”?", comment: "Title of a question. The placeholder is the name of a policy.")
        case .delete: LocalizedStringResource("Delete the policy “\(name)”?", comment: "Title of a question. The placeholder is the name of a policy.")
        }
    }

    static func actionTitle(_ act: Act) -> LocalizedStringResource {
        switch act {
        case .switchOn: LocalizedStringResource("Switch on policy", comment: "Button that switches a policy on. 'Policy' is a NetBird term.")
        case .switchOff: LocalizedStringResource("Switch off policy", comment: "Button that switches a policy off. 'Policy' is a NetBird term.")
        case .delete: LocalizedStringResource("Delete policy", comment: "Button that deletes a policy. 'Policy' is a NetBird term.")
        }
    }

    // MARK: Parts

    static let lockout = LocalizedStringResource("The device you are using seems to be on one side of this policy. You may lose the connection to this server.", comment: "Warning in the question before a policy is switched or deleted. The address of a peer on that side is also an address of this iPhone or iPad.")
    static let unknownDevice = LocalizedStringResource("Carnelian could not fully read the peers on both sides, so it does not know whether this device is one of them. If it is, you may lose the connection to this server.", comment: "In the question before a policy is switched or deleted. 'This device' is the iPhone or iPad.")

    static let outdated = LocalizedStringResource("Carnelian could not load everything again, so this may be out of date.", comment: "In the question before a policy is switched or deleted, after its sides and their peers.")
    static let unknownEffect = LocalizedStringResource("Carnelian does not know whether this policy allows or blocks traffic. Access may be lost, and traffic that was blocked may be allowed.", comment: "In the question before a policy is switched or deleted.")

    /// What the act does to the traffic.
    private struct Effects {
        private let actions: Set<String?>
        private let ends: Bool
        /// Of those that allow and those that block.
        private let allowsBothWays, blocksBothWays: Bool

        init(_ act: Act, _ policy: Policy, isCurrent: Bool) {
            ends = act != .switchOn
            // A rule that is off does nothing before and after, unless it is on by now. Switching on switches the rule too.
            let rules = (policy.rules ?? []).filter { act == .switchOn || !isCurrent || $0.isEnabled != false }
            allowsBothWays = rules.contains { $0.action == "accept" && $0.isBidirectional == true }
            blocksBothWays = rules.contains { $0.action == "drop" && $0.isBidirectional == true }
            actions = rules.isEmpty ? [nil] : Set(rules.map(\.action))
        }

        private var isUnknown: Bool { !actions.isSubset(of: ["accept", "drop"]) }
        /// Allowed traffic ends, or blocked traffic begins. A block that goes away cuts nobody off.
        var canCutOff: Bool { isUnknown || actions.contains(ends ? "accept" : "drop") }

        func sentences(_ act: Act) -> [LocalizedStringResource] {
            var sentences: [LocalizedStringResource] = []
            if actions.contains("accept") {
                let sentence = switch (ends, allowsBothWays) {
                case (true, false): LocalizedStringResource("This policy no longer allows access between its two sides. Other policies may still allow it.", comment: "In the question before a policy is switched off or deleted.")
                case (true, true): LocalizedStringResource("This policy no longer allows access between its two sides, in either direction. Other policies may still allow it.", comment: "In the question before a policy is switched off or deleted.")
                case (false, false): LocalizedStringResource("This policy allows access from its sources to its destinations as soon as it is on.", comment: "In the question before a policy is switched on, if somebody else changed it.")
                case (false, true): LocalizedStringResource("This policy allows access between its two sides in both directions as soon as it is on.", comment: "In the question before a policy is switched on, if somebody else changed it.")
                }
                sentences.append(sentence)
            }
            if actions.contains("drop") {
                let sentence = switch (ends, blocksBothWays) {
                case (true, false): LocalizedStringResource("This policy blocks traffic. Without it, traffic that it blocked may be allowed.", comment: "In the question before a policy is switched off or deleted.")
                case (true, true): LocalizedStringResource("This policy blocks traffic. Without it, traffic that it blocked may be allowed in both directions.", comment: "In the question before a policy is switched off or deleted.")
                case (false, false): LocalizedStringResource("This policy blocks traffic. As soon as it is on, its two sides may no longer reach each other, even if another policy allows it.", comment: "In the question before a policy is switched on. 'May no longer' is a possibility, not a ban.")
                case (false, true): LocalizedStringResource("This policy blocks traffic in both directions. As soon as it is on, its two sides may no longer reach each other, even if another policy allows it.", comment: "In the question before a policy is switched on. 'May no longer' is a possibility, not a ban.")
                }
                sentences.append(sentence)
            }
            if isUnknown {
                sentences.append(unknownEffect)
            }
            return sentences
        }
    }

    private static func changes(_ act: Act, _ facts: Facts) -> [LocalizedStringResource] {
        guard let changes = facts.changes else { return [] }
        let title = act == .delete
            ? LocalizedStringResource("Someone else changed this policy since you saw it, so Carnelian has not deleted it.", comment: "In the question that comes again before a policy is deleted.")
            : LocalizedStringResource("Someone else changed this policy since you saw it, so Carnelian has not switched it.", comment: "In the question that comes again before a policy is switched.")
        return [title] + (changes.isEmpty ? [] : [PolicyText.different] + changes)
    }

    /// Both sides with their number of peers.
    static func sides(_ policy: Policy, _ names: PolicyNames) -> [LocalizedStringResource] {
        guard let rules = policy.rules, !rules.isEmpty else {
            return [LocalizedStringResource("Carnelian could not read the sources and destinations of this policy.", comment: "In the question before a policy is deleted.")]
        }
        let sides = PolicyNames.End.allCases.map { ($0, names.side(rules, $0)) }
        guard rules.count > 1 else { return sides.map { sentence($1, $0) } }
        // Nobody in the answer does not mean nobody then.
        return sides.filter { !$1.namesNobody }.map { sentence($1, $0) } + [laterRules]
    }

    static let laterRules = LocalizedStringResource("This policy has several rules. The server can leave source groups out of the later ones, so there may be more sources than you see here.", comment: "On the page of a policy and in the question before it is deleted.")

    private static func sentence(_ side: PolicySide, _ end: PolicyNames.End) -> LocalizedStringResource {
        if side.namesNobody {
            return end == .source
                ? LocalizedStringResource("This policy names no sources.", comment: "In the question before a policy is switched or deleted. Nobody is on this side.")
                : LocalizedStringResource("This policy names no destinations.", comment: "In the question before a policy is switched or deleted. Nobody is on this side.")
        }
        guard side.isReadable, !side.members.isEmpty else {
            return end == .source
                ? LocalizedStringResource("Carnelian could not fully read the sources.", comment: "In the question before a policy is switched or deleted. Sources are one of its sides.")
                : LocalizedStringResource("Carnelian could not fully read the destinations.", comment: "In the question before a policy is switched or deleted. Destinations are one of its sides.")
        }
        let names = PeerQuestions.names(side.members.map(\.name))
        if side.members.count == 1, let kind = PolicyText.kind(side.members[0].kind) {
            return PolicyText.pair(PolicyText.sideTitle(end), LocalizedStringResource("\(names) (\(String(localized: kind)))", comment: "The one peer or resource on a side of a policy, after 'Sources:' or 'Destinations:'. The placeholders are its name and what it is. Example: 'nas (Peer)'."))
        }
        // The app names all of these, so it knows how many there are.
        let peers = side.members.count { $0.kind == .peer }
        let resources = side.members.count { if case .resource(let type) = $0.kind { type != "exit_node" } else { false } }
        guard side.members.contains(where: { $0.kind == .group }) else {
            guard peers + resources > 0 else { return PolicyText.pair(PolicyText.sideTitle(end), .finished(names)) }
            return including(names, String(localized: Self.content(peers, resources)), end)
        }
        guard let count = side.peerCount else {
            return end == .source
                ? LocalizedStringResource("Sources: \(names). Carnelian could not read how many peers these are.", comment: "In the question before a policy is switched or deleted. The placeholder is one or more names of groups.")
                : LocalizedStringResource("Destinations: \(names). Carnelian could not read how many peers these are.", comment: "In the question before a policy is switched or deleted. The placeholder is one or more names of groups.")
        }
        // A single peer or resource can be in one of the groups as well, so the two are not added. The larger number is certain.
        let content = String(localized: Self.content(max(count, peers), side.resourceCount.map { max($0, resources) } ?? 0))
        // Without this sentence, it would read as if there were none.
        guard side.resourceCount != nil else {
            return end == .source
                ? LocalizedStringResource("Sources: \(names). This includes: \(content). Carnelian could not read the number of network resources.", comment: "In the question before a policy is switched, deleted or saved. The first placeholder is one or more names, mostly of groups. The second is the number of peers on this side, there can be more. The groups may also have network resources, the app does not know how many. 'Network resource' is a NetBird term. Example: 'Sources: Office, Servers. This includes: 3 peers. Carnelian could not read …'")
                : LocalizedStringResource("Destinations: \(names). This includes: \(content). Carnelian could not read the number of network resources.", comment: "In the question before a policy is switched, deleted or saved. The first placeholder is one or more names, mostly of groups. The second is the number of peers on this side, there can be more. The groups may also have network resources, the app does not know how many. 'Network resource' is a NetBird term. Example: 'Destinations: Office, Servers. This includes: 3 peers. Carnelian could not read …'")
        }
        return including(names, content, end)
    }

    private static func including(_ names: String, _ content: String, _ end: PolicyNames.End) -> LocalizedStringResource {
        end == .source
            ? LocalizedStringResource("Sources: \(names). This includes: \(content).", comment: "In the question before a policy is switched, deleted or saved. The first placeholder is one or more names, mostly of groups. The second is what the app knows to be on this side, there can be more. Example: 'Sources: Office, Servers. This includes: 3 peers and 1 network resource.'")
            : LocalizedStringResource("Destinations: \(names). This includes: \(content).", comment: "In the question before a policy is switched, deleted or saved. The first placeholder is one or more names, mostly of groups. The second is what the app knows to be on this side, there can be more. Example: 'Destinations: Office, Servers. This includes: 3 peers and 1 network resource.'")
    }

    private static func content(_ peers: Int, _ resources: Int) -> LocalizedStringResource {
        let peerText = LocalizedStringResource("\(peers) peers", comment: "The number of peers in a group or on a side of a policy. 'Peer' is a NetBird term. It stands alone, or in '3 peers and 1 network resource'.")
        guard resources > 0 else { return peerText }
        let resourceText = LocalizedStringResource("\(resources) network resources", comment: "The number of network resources in a group or on a side of a policy. 'Network resource' is a NetBird term. It stands alone, or in '3 peers and 1 network resource'.")
        return peers == 0 ? resourceText : LocalizedStringResource("\(String(localized: peerText)) and \(String(localized: resourceText))", comment: "What is in one or more groups or on a side of a policy: peers first, network resources second. Example: '3 peers and 1 network resource'. It stands alone or after 'This includes:'.")
    }

    // MARK: Saving

    /// Why a policy is not saved without a question. Everything as it is sent.
    struct Risks {
        /// Access that is there now can go away.
        private(set) var loses = false
        /// The policy blocks before or after, or nobody knows what it does. Then every change can open or cut something.
        private(set) var changesBlock = false
        /// No action that the app knows.
        private(set) var isUnknown = false
        private(set) var allowsEveryProtocol = false, opensFullSSH = false, connectsAll = false
        /// Devices that fail a posture check can get in.
        private(set) var dropsChecks = false
        /// Groups that may sign in as any user from now on.
        private(set) var anyUserGroupIDs: Set<NetBirdGroup.ID> = []

        var asks: Bool { loses || changesBlock || allowsEveryProtocol || opensFullSSH || connectsAll || dropsChecks || !anyUserGroupIDs.isEmpty }

        /// `before` is nil for a new policy. `idsOfAll` are the groups named All.
        init(from before: PolicyDraft?, to after: PolicyDraft, idsOfAll: Set<NetBirdGroup.ID>) {
            func isFull(_ draft: PolicyDraft) -> Bool { draft.protocolName == PolicyDraft.sshProtocol && draft.ssh == .full }
            func goesToAll(_ draft: PolicyDraft) -> Bool { [draft.source, draft.destination].allSatisfy { !$0.groups.isDisjoint(with: idsOfAll) } }
            guard let before else {
                (opensFullSSH, connectsAll, anyUserGroupIDs) = (isFull(after), goesToAll(after), Self.anyUserGroupIDs(after))
                return
            }
            var same = after
            (same.name, same.description) = (before.name, before.description)
            guard !same.isSame(as: before) else { return }
            let actions: Set = [before.action, after.action]
            changesBlock = actions != ["accept"]
            isUnknown = !actions.isSubset(of: ["accept", "drop"])
            guard !changesBlock else {
                // One that did not allow anything opens all of it.
                if before.action != "accept", after.action == "accept" { (opensFullSSH, connectsAll, anyUserGroupIDs) = (isFull(after), goesToAll(after), Self.anyUserGroupIDs(after)) }
                return
            }

            opensFullSSH = isFull(after) && !isFull(before)
            connectsAll = goesToAll(after) && !goesToAll(before)
            allowsEveryProtocol = after.protocolName == "all" && before.protocolName != "all"
            if !isFull(before) { anyUserGroupIDs = Self.anyUserGroupIDs(after).subtracting(Self.anyUserGroupIDs(before)) }
            dropsChecks = !before.postureCheckIDs.isSubset(of: after.postureCheckIDs)
            // One that is off gives no access.
            guard before.isEnabled else { return }
            loses = !after.isEnabled || before.isBidirectional && !after.isBidirectional
                || !after.postureCheckIDs.isSubset(of: before.postureCheckIDs)
                || !after.source.keeps(before.source) || !after.destination.keeps(before.destination)
                || before.protocolName != after.protocolName && (!allowsEveryProtocol || before.protocolName == PolicyDraft.sshProtocol)
                || before.protocolName == after.protocolName && !PortsText.covers(after.ports, before.ports)
                || losesUsers(from: before, to: after)
        }

        private static func anyUserGroupIDs(_ draft: PolicyDraft) -> Set<NetBirdGroup.ID> { Set(draft.sshUsers.filter { $0.value == nil }.keys) }

        /// Of the groups that stay a source. The others are lost anyway.
        private func losesUsers(from before: PolicyDraft, to after: PolicyDraft) -> Bool {
            guard before.protocolName == PolicyDraft.sshProtocol, after.protocolName == before.protocolName, after.ssh != .full else { return false }
            let old = before.sshUsers, new = after.sshUsers
            return before.source.groups.intersection(after.source.groups).contains { id in
                // Full access before, or any user.
                guard let users = new[id].flatMap(\.self) else { return false }
                guard before.ssh != .full, let was = old[id].flatMap(\.self) else { return true }
                return !was.isSubset(of: users)
            }
        }
    }

    /// Before a policy is saved. `now` and `before` are what the server has, nil for a new one. `shown` is `after` to look at.
    static func save(
        _ now: Policy?, _ before: PolicyDraft?, _ after: PolicyDraft, shown: Policy, idsOfAll: Set<NetBirdGroup.ID>, _ facts: Facts, perform: @escaping () async -> Void
    ) -> ChangeWarning {
        let risks = Risks(from: before, to: after, idsOfAll: idsOfAll), staysOff = before?.isEnabled != true && !after.isEnabled
        // What a block does on its way in or out is the same as with the switch alone.
        let block: (act: Act, effects: Effects)? = if let before, risks.changesBlock, before.isEnabled != after.isEnabled {
            before.isEnabled ? now.map { (.switchOff, Effects(.switchOff, $0, isCurrent: true)) } : (.switchOn, Effects(.switchOn, shown, isCurrent: true))
        } else { nil }
        var sentences: [LocalizedStringResource] = []
        if let block {
            sentences += block.effects.sentences(block.act)
        } else if staysOff {
            sentences.append(LocalizedStringResource("This policy is off, so nothing changes for the traffic until someone switches it on.", comment: "In the question before a policy is saved."))
        } else if risks.isUnknown {
            sentences.append(unknownEffect)
        } else if risks.changesBlock {
            sentences.append(LocalizedStringResource("This policy blocks traffic. With these changes, access can be lost, and traffic that was blocked can be allowed.", comment: "In the question before a policy is saved."))
        } else if risks.loses {
            sentences.append(LocalizedStringResource("With these changes, access that this policy gives now can stop working. Other policies may still allow it.", comment: "In the question before a policy is saved."))
        }
        if let before, !before.isEnabled, after.isEnabled, !risks.changesBlock { sentences += Effects(.switchOn, shown, isCurrent: true).sentences(.switchOn) }
        let widening = widening(risks, shown, facts.names)
        if !after.isEnabled, !widening.isEmpty {
            // Nobody asks again when it goes on.
            sentences.append(LocalizedStringResource("As soon as the policy is on, this applies:", comment: "In the question before a policy is saved that is off afterwards. Full sentences follow that say what the changes open, for example 'The sources can sign in on the destinations as any user.'"))
        }
        sentences += widening
        if after.protocolName != PolicyDraft.sshProtocol, let rule = now?.rules?.first, let access = PolicyText.sshAccess(rule, facts.names), access != .full {
            sentences.append(LocalizedStringResource("The limit to certain SSH users goes with it: \(String(localized: PolicyText.ssh(access)))", comment: "In the question before a policy for SSH becomes one for another protocol. The placeholder is one or more groups, each with the users it could sign in as."))
        }
        if let changes = facts.changes {
            sentences += [LocalizedStringResource("This is what changes:", comment: "Sentence in the question before a policy is saved. 'This' is what follows: one line for each part that changes, with its new value or what is added and removed. Example of a line: 'Ports: 443'.")] + changes
        } else if let rule = shown.rules?.first {
            sentences.append(PolicyText.summary(rule))
        }
        sentences += sides(shown, facts.names)
        if !facts.isCurrent { sentences.append(outdated) }
        let canCutOff = block?.effects.canCutOff ?? (!staysOff && (risks.loses || risks.changesBlock))
        if canCutOff, facts.ownDevice == .unknown { sentences.append(unknownDevice) }
        let name = PolicyText.name(shown)
        return ChangeWarning(
            title: before == nil
                ? LocalizedStringResource("Create the policy “\(name)”?", comment: "Title of a question. The placeholder is the name of a policy.")
                : LocalizedStringResource("Save the changes to the policy “\(name)”?", comment: "Title of a question. The placeholder is the name of a policy."),
            consequence: LocalizedStringResource(paragraphs: sentences), selfLockout: canCutOff && facts.ownDevice == .isIn ? lockout : nil,
            actionTitle: before == nil
                ? LocalizedStringResource("Create policy", comment: "Button that creates a policy. 'Policy' is a NetBird term.")
                : LocalizedStringResource("Save changes", comment: "Button that sends confirmed changes to the server."),
            perform: perform
        )
    }

    /// What the changes open.
    private static func widening(_ risks: Risks, _ shown: Policy, _ names: PolicyNames) -> [LocalizedStringResource] {
        var sentences: [LocalizedStringResource] = []
        if risks.connectsAll {
            sentences.append(LocalizedStringResource("This policy goes from All to All, so what it allows counts between all peers in the network.", comment: "In the question before a policy is saved. All is the NetBird group with every peer, do not translate it. 'Counts' means: applies."))
        }
        if risks.allowsEveryProtocol {
            sentences.append(LocalizedStringResource("This policy allows every protocol on every port then.", comment: "In the question before a policy is saved that was for one protocol."))
        }
        if risks.opensFullSSH { sentences.append(PolicyText.fullAccessText) }
        if !risks.anyUserGroupIDs.isEmpty {
            let groups = names.side(shown.rules ?? [], .source).members.filter { risks.anyUserGroupIDs.contains($0.id) }.map(\.name.withBreakPoints).joined(separator: ", ")
            sentences.append(LocalizedStringResource("Whoever is in \(groups) can sign in on the destinations as any user.", comment: "In the question before a policy for SSH is saved. The placeholder is one or more names of groups."))
        }
        if risks.dropsChecks {
            sentences.append(LocalizedStringResource("Sources no longer have to pass the posture checks that you take away, so this policy can allow access for more devices.", comment: "In the question before a policy is saved. 'Posture checks' is a NetBird term."))
        }
        return sentences
    }
}

private extension PolicyDraft {
    /// Of a limited one, by group. Nil is any user. The server takes a star for that, too.
    var sshUsers: [NetBirdGroup.ID: Set<String>?] {
        guard protocolName == Self.sshProtocol, case .limited(let users) = ssh else { return [:] }
        return users.mapValues { $0.isEmpty || $0.contains("*") ? nil : Set($0) }
    }
}

private extension PolicyDraft.Side {
    var groups: Set<NetBirdGroup.ID> { if case .groups(let ids) = self { ids } else { [] } }

    /// Whether everybody of `old` is certainly still there.
    func keeps(_ old: PolicyDraft.Side) -> Bool {
        if case .groups(let ids) = old { ids.isSubset(of: groups) } else { self == old }
    }
}
