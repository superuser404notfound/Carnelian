import Foundation
import NetBirdKit

/// What a question can say about the groups and policies around a peer. Nil lists could not be read.
struct PeerSurroundings {
    var groups: ModelList<NetBirdGroup>?
    var groupsProblem: APIError?
    var policies: ModelList<Policy>?
}

extension LocalizedStringResource {
    /// A text that is in the user's language already.
    static func finished(_ text: String) -> Self {
        Self("\(text)", comment: "A text that is finished already. Do not translate.")
    }

    init(paragraphs: [LocalizedStringResource]) {
        self = .finished(paragraphs.map { String(localized: $0) }.joined(separator: "\n\n"))
    }
}

/// The sentences of the questions before a change to a peer.
enum PeerQuestions {
    /// A name or two help to recognise what is meant, a hundred would hide the question.
    private static let nameLimit = 5

    static func names(_ names: [String]) -> String {
        var shown = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.prefix(nameLimit).map(\.withBreakPoints)
        if names.count > nameLimit { shown.append("…") }
        return shown.joined(separator: ", ")
    }

    // MARK: Deleting

    static func delete(_ peer: Peer, surroundings: PeerSurroundings, ownAddresses: Set<String>, perform: @escaping () async -> Void) -> ChangeWarning {
        let name = peer.displayName.withBreakPoints
        var sentences = [LocalizedStringResource("\(name) will no longer be able to use this network. To come back, it has to be added again.", comment: "Text of the question before a peer is deleted. The placeholder is its name.")]
        if let groups = surroundings.groups {
            let impact = impact(ofRemoving: peer, groups: groups.items, policies: surroundings.policies?.items ?? [])
            if !impact.groupNames.isEmpty { sentences.append(LocalizedStringResource("It is in \(impact.groupNames.count) groups: \(names(impact.groupNames)).", comment: "In the question before a peer is deleted. The first placeholder is a number, the second the names of the groups.")) }
            // Not added to the number above, the same group can be in both.
            let unread = impact.unreadableGroups + groups.skipped
            if unread > 0 {
                sentences.append(LocalizedStringResource("Carnelian could not read all members of \(unread) groups, so it may be in more.", comment: "In the question before a peer is deleted. The placeholder is a number."))
            }
            sentences += policySentences(impact, surroundings.policies) { count, names in
                LocalizedStringResource("\(count) policies include this peer: \(names).", comment: "In the question before a peer is deleted. The first placeholder is a number, the second the names of the policies.")
            }
        } else {
            sentences.append(LocalizedStringResource("Carnelian could not read the groups, so it cannot say which groups and policies this peer is in.", comment: "In the question before a peer is deleted."))
        }
        return ChangeWarning(
            title: LocalizedStringResource("Delete the peer “\(name)”?", comment: "Title of a question. The placeholder is the name of a peer."),
            consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: isThisDevice(peer, ownAddresses) ? lockout : nil,
            actionTitle: LocalizedStringResource("Delete peer", comment: "Button that removes a peer from the network. 'Peer' is a NetBird term."),
            perform: perform
        )
    }

    // MARK: Saving

    struct Risks {
        var isRenamed = false
        /// Nil if the server sent none, or the one that is known is out of date.
        var oldDNSName: String?
        var addresses: [(old: String, new: String)] = []
        var switchesOffSSH = false
        var switchesOnLoginExpiration = false
        var switchesOnInactivityExpiration = false
        var leaves: Set<String> = []
        var isEmpty: Bool { !isRenamed && addresses.isEmpty && !switchesOffSSH && !switchesOnLoginExpiration && !switchesOnInactivityExpiration && leaves.isEmpty }
    }

    static func save(_ peer: Peer, risks: Risks, surroundings: PeerSurroundings, isThisDevice: Bool, perform: @escaping () async -> Void) -> ChangeWarning {
        var sentences: [LocalizedStringResource] = []
        if risks.isRenamed {
            sentences.append(
                risks.oldDNSName.map { LocalizedStringResource("The DNS name changes with the name. Whatever uses \($0.withBreakPoints) no longer finds this peer.", comment: "In the question before a peer is saved. The placeholder is a DNS name.") }
                    ?? LocalizedStringResource("The DNS name changes with the name. Whatever uses the old one no longer finds this peer.", comment: "In the question before a peer is saved.")
            )
        }
        for (old, new) in risks.addresses {
            guard !old.isEmpty else {
                sentences.append(LocalizedStringResource("The peer gets the address \(new.withBreakPoints).", comment: "In the question before a peer is saved. It had no such address before. The placeholder is an IP address."))
                continue
            }
            sentences.append(LocalizedStringResource("The address changes from \(old.withBreakPoints) to \(new.withBreakPoints). Devices that use the old address no longer reach this peer.", comment: "In the question before a peer is saved. The placeholders are IP addresses."))
        }
        if risks.switchesOffSSH {
            sentences.append(LocalizedStringResource("SSH access through NetBird is switched off for this peer.", comment: "In the question before a peer is saved."))
        }
        // Both only count if the account has them switched on too, and the app does not know that.
        if risks.switchesOnLoginExpiration {
            // From the last login, also while the peer is connected.
            sentences.append(LocalizedStringResource("Its login can then expire. If the last sign-in is too long ago, the peer may go offline soon and stay offline until someone signs in on it.", comment: "In the question before a peer is saved. 'Login expires' was switched on."))
        }
        if risks.switchesOnInactivityExpiration {
            // Only while it is offline, so nobody is cut off.
            sentences.append(LocalizedStringResource("After it was offline for too long, this peer may need a new sign-in before it can connect.", comment: "In the question before a peer is saved. 'Login expires when inactive' was switched on."))
        }
        if !risks.leaves.isEmpty {
            let groups = surroundings.groups?.items ?? []
            let left = groups.filter { risks.leaves.contains($0.id) }.map(\.displayName)
            sentences.append(LocalizedStringResource("It leaves \(left.count) groups: \(names(left)).", comment: "In the question before a peer is saved. The first placeholder is a number, the second the names of the groups."))
            sentences += policySentences(impact(ofLeaving: risks.leaves, policies: surroundings.policies?.items ?? []), surroundings.policies) { count, names in
                LocalizedStringResource("\(count) policies apply to the groups it leaves: \(names). Other policies may still allow access.", comment: "In the question before a peer leaves groups. The first placeholder is a number, the second the names of the policies.")
            }
        }
        let mayLoseConnection = !risks.addresses.isEmpty || risks.switchesOnLoginExpiration || !risks.leaves.isEmpty
        return ChangeWarning(
            title: LocalizedStringResource("Save the changes to the peer “\(peer.displayName.withBreakPoints)”?", comment: "Title of a question. The placeholder is the name of a peer."),
            consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: mayLoseConnection && isThisDevice ? lockout : nil,
            actionTitle: LocalizedStringResource("Save changes", comment: "Button that sends confirmed changes to the server."),
            perform: perform
        )
    }

    // MARK: Parts

    /// `affected` puts the number and the names of the policies into a sentence.
    static func policySentences(_ impact: PeerImpact, _ policies: ModelList<Policy>?, affected: (Int, String) -> LocalizedStringResource) -> [LocalizedStringResource] {
        guard let policies else {
            return [LocalizedStringResource("Carnelian could not read the policies, so it cannot say which ones this affects.", comment: "In a question before a change to a peer or a group.")]
        }
        var sentences: [LocalizedStringResource] = []
        if !impact.policyNames.isEmpty {
            sentences.append(affected(impact.policyNames.count, names(impact.policyNames)))
        }
        let unread = impact.unreadablePolicies + policies.skipped
        if impact.policyNames.isEmpty, unread == 0 {
            sentences.append(LocalizedStringResource("No active policy is affected.", comment: "In a question before peers are deleted or leave groups."))
        }
        if unread > 0 {
            sentences.append(LocalizedStringResource("Carnelian could not fully read \(unread) policies, so they may be affected too.", comment: "In a question before a change to a peer or a group. The placeholder is a number. 'They' are these policies, so the second half depends on the number too."))
        }
        return sentences
    }

    /// A guess: another VPN can use the same address.
    static func isThisDevice(_ peer: Peer, _ ownAddresses: Set<String>) -> Bool {
        !ownAddresses.isDisjoint(with: [peer.ip, peer.ipv6].compactMap(\.self).compactMap(DeviceAddresses.normalized))
    }

    /// For several peers at once.
    static var lockoutOfOne: LocalizedStringResource {
        LocalizedStringResource("One of these peers seems to be the device you are using. You may lose the connection to this server.", comment: "Warning in the question before peers leave a group, or before their user is blocked or deleted. The address of one of them is also an address of this iPhone or iPad.")
    }

    private static var lockout: LocalizedStringResource {
        LocalizedStringResource("This seems to be the device you are using. You may lose the connection to this server.", comment: "Warning in a question. The address of the peer is also an address of this iPhone or iPad.")
    }
}
