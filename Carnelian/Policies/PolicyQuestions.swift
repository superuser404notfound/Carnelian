import Foundation
import NetBirdKit

/// The questions before a policy is switched or deleted.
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
                sentences.append(LocalizedStringResource("Carnelian could not load everything again, so this may be out of date.", comment: "In the question before a policy is switched or deleted, after its sides and their peers."))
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
                case (false, false): LocalizedStringResource("This policy blocks traffic. As soon as it is on, its two sides may no longer reach each other, even if another policy allows it.", comment: "In the question before a policy is switched on.")
                case (false, true): LocalizedStringResource("This policy blocks traffic in both directions. As soon as it is on, its two sides may no longer reach each other, even if another policy allows it.", comment: "In the question before a policy is switched on.")
                }
                sentences.append(sentence)
            }
            if isUnknown {
                sentences.append(LocalizedStringResource("Carnelian does not know whether this policy allows or blocks traffic. Access may be lost, and traffic that was blocked may be allowed.", comment: "In the question before a policy is switched or deleted."))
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
        var sentences = PolicyNames.End.allCases.map { sentence(names.side(rules, $0), $0) }
        if rules.count > 1 { sentences.append(laterRules) }
        return sentences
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
            return PolicyText.pair(PolicyText.sideTitle(end), LocalizedStringResource("\(names) (\(String(localized: kind)))", comment: "A side of a policy. The placeholders are a name and what it is, for example 'Peer'."))
        }
        guard let count = side.peerCount else {
            return end == .source
                ? LocalizedStringResource("Sources: \(names). Carnelian could not read how many peers these are.", comment: "In the question before a policy is switched or deleted. The placeholder is one or more names of groups.")
                : LocalizedStringResource("Destinations: \(names). Carnelian could not read how many peers these are.", comment: "In the question before a policy is switched or deleted. The placeholder is one or more names of groups.")
        }
        let content = String(localized: content(count, side.resourceCount ?? 0))
        return end == .source
            ? LocalizedStringResource("Sources: \(names), with \(content).", comment: "In the question before a policy is switched or deleted. The placeholders are one or more names of groups and what is in them, for example '3 peers'.")
            : LocalizedStringResource("Destinations: \(names), with \(content).", comment: "In the question before a policy is switched or deleted. The placeholders are one or more names of groups and what is in them, for example '3 peers'.")
    }

    private static func content(_ peers: Int, _ resources: Int) -> LocalizedStringResource {
        let peerText = LocalizedStringResource("\(peers) peers", comment: "The number of peers in a group. 'Peer' is a NetBird term.")
        guard resources > 0 else { return peerText }
        let resourceText = LocalizedStringResource("\(resources) network resources", comment: "The number of network resources in a group. 'Network resource' is a NetBird term.")
        return peers == 0 ? resourceText : LocalizedStringResource("\(String(localized: peerText)) and \(String(localized: resourceText))", comment: "What is in a group, for example '3 peers and 1 network resource'.")
    }
}
