import Foundation
import NetBirdKit

/// The sentences of the questions before a change to a group.
enum GroupQuestions {
    // MARK: Deleting

    /// `isCurrent` is false if the group could not be loaded again before asking. `invites` is nil if they could not be read.
    static func delete(_ group: NetBirdGroup, isCurrent: Bool, invites: ModelList<UserInvite>?, perform: @escaping () async -> Void) -> ChangeWarning {
        let name = group.displayName.withBreakPoints
        let members = switch group.peerCount {
        case 0?: LocalizedStringResource("No peer is in this group.", comment: "On the page of a group and in the question before it is deleted.")
        case let count?: LocalizedStringResource("\(count) peers are in this group. They stay in the network.", comment: "In the question before a group is deleted. The placeholder is a number. 'They' are these peers, so the second sentence depends on the number too.")
        case nil: LocalizedStringResource("Carnelian could not read how many peers are in this group.", comment: "In the question before a group is deleted.")
        }
        var sentences = [members]
        if !isCurrent, group.peerCount != nil {
            sentences.append(LocalizedStringResource("Carnelian could not load the group again, so this number may be old.", comment: "In the question before a group is deleted, after the number of peers in it."))
        }
        sentences.append(LocalizedStringResource("If something still uses the group, for example a route, the server refuses and keeps it.", comment: "In the question before a group is deleted."))
        sentences += inviteSentences(group.id, invites)
        return ChangeWarning(
            title: LocalizedStringResource("Delete the group “\(name)”?", comment: "Title of a question. The placeholder is the name of a group."),
            consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: nil,
            actionTitle: LocalizedStringResource("Delete group", comment: "Button that deletes a group. 'Group' is an ordinary word here, translate it."),
            perform: perform
        )
    }

    /// NetBird 0.86.0 deletes the group in spite of an open invite, and refuses every change to a user with a deleted group.
    private static func inviteSentences(_ id: NetBirdGroup.ID, _ invites: ModelList<UserInvite>?) -> [LocalizedStringResource] {
        let names = (invites?.items ?? []).filter { $0.autoGroupIDs?.contains(id) == true }.map(\.displayName)
        var sentences: [LocalizedStringResource] = []
        if !names.isEmpty {
            sentences.append(LocalizedStringResource("Open invites do not keep the server from deleting the group. These have this group: \(PeerQuestions.names(names)). Whoever accepts one later gets a deleted group, and Carnelian cannot change or block this user then.", comment: "In the question before a group is deleted, after the sentence that the server refuses if something uses the group. The placeholder is one or more names of invited people, 'these' are their invites. 'This user' is whoever accepts one."))
        }
        if invites.map({ $0.skipped > 0 || $0.items.contains { $0.autoGroupIDs == nil } }) ?? true {
            sentences.append(LocalizedStringResource("Carnelian could not check all open invites, and they do not keep the server from deleting the group. If one has this group, whoever accepts it later gets a deleted group, and Carnelian cannot change or block this user then.", comment: "In the question before a group is deleted, after the sentence that the server refuses if something uses the group. 'They' are the invites, 'this user' is whoever accepts one."))
        }
        return sentences
    }

    // MARK: Saving

    /// Only for peers that leave. Nothing else in the form can take access away.
    static func save(_ group: NetBirdGroup, leaving: [String], isLeftEmpty: Bool, policies: ModelList<Policy>?, isThisDevice: Bool, perform: @escaping () async -> Void) -> ChangeWarning {
        var sentences = [LocalizedStringResource("\(leaving.count) peers leave this group: \(PeerQuestions.names(leaving)).", comment: "In the question before a group is saved. The first placeholder is a number, the second the names of the peers.")]
        if isLeftEmpty {
            sentences.append(LocalizedStringResource("No peer is left in it then.", comment: "In the question before a group is saved, after the sentence about the peers that leave it."))
        }
        sentences += PeerQuestions.policySentences(impact(ofLeaving: [group.id], policies: policies?.items ?? []), policies) { count, names in
            LocalizedStringResource("\(count) active policies use this group: \(names). Other policies may still allow access.", comment: "In the question before peers leave a group. The first placeholder is a number, the second the names of the policies.")
        }
        return ChangeWarning(
            title: LocalizedStringResource("Save the changes to the group “\(group.displayName.withBreakPoints)”?", comment: "Title of a question. The placeholder is the name of a group."),
            consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: isThisDevice ? PeerQuestions.lockoutOfOne : nil,
            actionTitle: LocalizedStringResource("Save changes", comment: "Button that sends confirmed changes to the server."),
            perform: perform
        )
    }
}
