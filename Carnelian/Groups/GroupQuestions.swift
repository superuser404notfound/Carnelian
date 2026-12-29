import Foundation
import NetBirdKit

/// The sentences of the questions before a change to a group.
enum GroupQuestions {
    // MARK: Deleting

    /// `isCurrent` is false if the group could not be loaded again before asking.
    static func delete(_ group: NetBirdGroup, isCurrent: Bool, perform: @escaping () async -> Void) -> ChangeWarning {
        let name = group.displayName.withBreakPoints
        let members = switch group.peerCount {
        case 0?: LocalizedStringResource("No peer is in this group.", comment: "On the page of a group and in the question before it is deleted.")
        case let count?: LocalizedStringResource("\(count) peers are in this group. They stay in the network.", comment: "In the question before a group is deleted. The placeholder is a number.")
        case nil: LocalizedStringResource("Carnelian could not read how many peers are in this group.", comment: "In the question before a group is deleted.")
        }
        var sentences = [members]
        if !isCurrent, group.peerCount != nil {
            sentences.append(LocalizedStringResource("Carnelian could not load the group again, so this number may be old.", comment: "In the question before a group is deleted, after the number of peers in it."))
        }
        sentences.append(LocalizedStringResource("If something still uses the group, for example a route, the server refuses and keeps it.", comment: "In the question before a group is deleted."))
        return ChangeWarning(
            title: LocalizedStringResource("Delete \(name)?", comment: "Title of a question. The placeholder is the name of a peer or a group."),
            consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: nil,
            actionTitle: LocalizedStringResource("Delete group", comment: "Button that deletes a group. 'Group' is a NetBird term."),
            perform: perform
        )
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
            title: LocalizedStringResource("Save the changes to \(group.displayName.withBreakPoints)?", comment: "Title of a question. The placeholder is the name of a peer or a group."),
            consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: isThisDevice ? LocalizedStringResource("One of these peers seems to be the device you are using. You may lose the connection to this server.", comment: "Warning in the question before peers leave a group. The address of one of them is also an address of this iPhone or iPad.") : nil,
            actionTitle: LocalizedStringResource("Save changes", comment: "Button that sends confirmed changes to the server."),
            perform: perform
        )
    }
}
