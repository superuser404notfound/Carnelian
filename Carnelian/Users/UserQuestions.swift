import Foundation
import NetBirdKit

/// The peers of a user, as far as the app knows them.
struct UserPeers {
    /// Nil if they were never read.
    let names: [String]?
    /// Peers that may belong to the user too. The app could not read enough of them to tell.
    let unreadable: Int
    /// False if the latest load failed.
    let isCurrent: Bool
    /// One of them has an address of this device.
    let hasThisDevice: Bool

    init(of user: User, list: ModelList<Peer>?, isCurrent: Bool, ownAddresses: Set<String>) {
        let peers = list?.items.filter { $0.userID == user.id }
        names = peers?.map(\.displayName)
        // The server writes an empty ID for a peer without a user.
        unreadable = list.map { list in list.skipped + list.items.count { $0.userID == nil } } ?? 0
        self.isCurrent = isCurrent
        hasThisDevice = peers?.contains { PeerQuestions.isThisDevice($0, ownAddresses) } ?? false
    }
}

/// The sentences of the questions before a change to a user.
enum UserQuestions {
    // MARK: Access

    static func block(_ user: User, peers: UserPeers, perform: @escaping () async -> Void) -> ChangeWarning {
        let name = user.displayName.withBreakPoints
        var sentences = [LocalizedStringResource("\(name) can no longer use this network.", comment: "In the question before a user is blocked or deleted. The placeholder is their name.")]
        if let names = peers.names, !names.isEmpty {
            sentences.append(LocalizedStringResource("\(names.count) peers can no longer connect: \(PeerQuestions.names(names)).", comment: "In the question before a user is blocked. The first placeholder is a number, the second the names of their peers."))
        }
        sentences += doubts(peers, unread: LocalizedStringResource("Carnelian could not read the peers, so it does not know how many can no longer connect.", comment: "In the question before a user is blocked."))
        if peers.names?.isEmpty == false {
            sentences.append(LocalizedStringResource("After unblocking, someone has to sign in again on each of their peers.", comment: "In the question before a user is blocked, after the number of their peers."))
        }
        return ChangeWarning(
            title: LocalizedStringResource("Block \(name)?", comment: "Title of a question. The placeholder is the name of a user."),
            consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: peers.hasThisDevice ? PeerQuestions.lockoutOfOne : nil,
            actionTitle: UserAction.block.title,
            perform: perform
        )
    }

    static func unblock(_ user: User, perform: @escaping () async -> Void) -> ChangeWarning {
        let name = user.displayName.withBreakPoints
        return ChangeWarning(
            title: LocalizedStringResource("Unblock \(name)?", comment: "Title of a question. The placeholder is the name of a user."),
            consequence: LocalizedStringResource("\(name) can use this network again. Someone has to sign in on their peers again before these can connect.", comment: "Text of the question before a user is unblocked. The placeholder is their name."),
            selfLockout: nil,
            actionTitle: UserAction.unblock.title,
            perform: perform
        )
    }

    // MARK: Deleting

    static func reject(_ user: User, perform: @escaping () async -> Void) -> ChangeWarning {
        ChangeWarning(
            title: LocalizedStringResource("Reject \(user.displayName.withBreakPoints)?", comment: "Title of a question. The placeholder is the name of a user who waits for approval."),
            consequence: LocalizedStringResource("This deletes the user. If their login still works, they may come back and wait for approval again.", comment: "Text of the question before a user who waits for approval is rejected."),
            selfLockout: nil,
            actionTitle: UserAction.reject.title,
            perform: perform
        )
    }

    static func delete(_ user: User, peers: UserPeers, perform: @escaping () async -> Void) -> ChangeWarning {
        let name = user.displayName.withBreakPoints
        let isService = user.isServiceUser == true
        var sentences = [
            isService
                ? LocalizedStringResource("\(name) can no longer use this network. Their access tokens stop working.", comment: "In the question before a service user is deleted. The placeholder is their name.")
                : LocalizedStringResource("\(name) can no longer use this network.", comment: "In the question before a user is blocked or deleted. The placeholder is their name."),
        ]
        if let names = peers.names, !names.isEmpty {
            sentences.append(LocalizedStringResource("\(names.count) peers are deleted too: \(PeerQuestions.names(names)).", comment: "In the question before a user is deleted. The first placeholder is a number, the second the names of their peers."))
        }
        if !isService {
            sentences += doubts(peers, unread: LocalizedStringResource("Carnelian could not read the peers, so it does not know how many are deleted too.", comment: "In the question before a user is deleted."))
            sentences.append(LocalizedStringResource("If their login still works, they may come back as a new user.", comment: "In the question before a user is deleted."))
        }
        return ChangeWarning(
            title: LocalizedStringResource("Delete \(name)?", comment: "Title of a question. The placeholder is the name of a peer, a user or a group."),
            consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: peers.hasThisDevice ? PeerQuestions.lockoutOfOne : nil,
            actionTitle: UserAction.delete.title,
            perform: perform
        )
    }

    /// What the number of peers does not say.
    static func doubts(_ peers: UserPeers, unread: LocalizedStringResource) -> [LocalizedStringResource] {
        guard let names = peers.names else { return [unread] }
        var sentences: [LocalizedStringResource] = []
        if names.isEmpty, peers.unreadable == 0 {
            sentences.append(LocalizedStringResource("No peer belongs to this user.", comment: "On the page of a user and in the question before they are blocked or deleted."))
        }
        if peers.unreadable > 0 {
            sentences.append(LocalizedStringResource("Carnelian could not fully read \(peers.unreadable) peers, so they may belong to this user.", comment: "On the page of a user and in the question before they are blocked or deleted. The placeholder is a number."))
        }
        if !peers.isCurrent {
            sentences.append(LocalizedStringResource("Carnelian could not load the peers again, so this may be out of date.", comment: "On the page of a user and in the question before they are blocked or deleted, after their peers."))
        }
        return sentences
    }

    // MARK: Saving

    /// What in a change can take something away.
    struct Risks: Equatable {
        /// The old and the new role, as the server writes them.
        struct Roles: Equatable {
            let old: String?
            let new: String
        }

        var makesOwner = false
        var lowersRole: Roles?
        var removes: Set<NetBirdGroup.ID> = []

        var isEmpty: Bool { self == Risks() }
        func covers(_ other: Risks) -> Bool {
            (makesOwner || !other.makesOwner) && (other.lowersRole == nil || other.lowersRole == lowersRole) && removes.isSuperset(of: other.removes)
        }
    }

    /// `removed` are the names of the groups. `movesPeers` is the setting of the account, nil if it could not be read.
    static func save(_ user: User, risks: Risks, removed: [String], movesPeers: Bool?, perform: @escaping () async -> Void) -> ChangeWarning {
        let name = user.displayName.withBreakPoints
        var sentences: [LocalizedStringResource] = []
        if risks.makesOwner {
            sentences.append(LocalizedStringResource("\(name) becomes the owner of this network, and you become an admin. Only the new owner can give the role back to you.", comment: "In the question before a user is saved. The user of the app gives the role Owner to them. The placeholder is their name."))
        }
        if let roles = risks.lowersRole {
            let (old, new) = (String(localized: UserRole.title(roles.old ?? "")), String(localized: UserRole.title(roles.new)))
            sentences.append(LocalizedStringResource("Their role changes from \(old) to \(new), so they may see and change less in NetBird than before.", comment: "In the question before a user is saved. The placeholders are roles, for example Admin and Auditor."))
        }
        if !removed.isEmpty {
            sentences.append(LocalizedStringResource("New peers of this user no longer join \(removed.count) groups: \(PeerQuestions.names(removed)).", comment: "In the question before a user is saved. The first placeholder is a number, the second the names of the groups."))
            let consequence = switch movesPeers {
            case true?: LocalizedStringResource("The peers they already have leave these groups too.", comment: "In the question before a user is saved, after the auto-assigned groups that are removed.")
            case false?: LocalizedStringResource("The peers they already have stay in these groups.", comment: "In the question before a user is saved, after the auto-assigned groups that are removed.")
            case nil: LocalizedStringResource("The peers they already have may leave these groups too. Carnelian could not read how the account is set.", comment: "In the question before a user is saved, after the auto-assigned groups that are removed.")
            }
            sentences.append(consequence)
        }
        return ChangeWarning(
            title: LocalizedStringResource("Save the changes to \(name)?", comment: "Title of a question. The placeholder is the name of a peer, a user or a group."),
            consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: nil,
            actionTitle: LocalizedStringResource("Save changes", comment: "Button that sends confirmed changes to the server."),
            perform: perform
        )
    }
}
