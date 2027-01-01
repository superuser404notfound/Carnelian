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
    /// None was found, but one that could not be read may have it.
    var mayHaveThisDevice: Bool { !hasThisDevice && (names == nil || unreadable > 0 || !isCurrent) }
    /// Certainly none.
    var isEmpty: Bool { names?.isEmpty == true && unreadable == 0 && isCurrent }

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
    private static let unknownDevice = LocalizedStringResource("Carnelian could not fully read the peers of this user, so it does not know whether this device is one of them. If it is, you may lose the connection to this server.", comment: "In the question before a user is blocked, deleted or saved, if that can cut off their peers. 'This device' is the iPhone or iPad.")

    // MARK: Access

    static func block(_ user: User, peers: UserPeers, perform: @escaping () async -> Void) -> ChangeWarning {
        let name = user.displayName.withBreakPoints
        var sentences = [LocalizedStringResource("\(name) will no longer be able to use this network.", comment: "In the question before a user is blocked or deleted. The placeholder is their name.")]
        if let names = peers.names, !names.isEmpty {
            sentences.append(LocalizedStringResource("\(names.count) peers can no longer connect: \(PeerQuestions.names(names)).", comment: "In the question before a user is blocked. The first placeholder is a number, the second the names of their peers."))
        }
        sentences += doubts(peers, unread: LocalizedStringResource("Carnelian could not read the peers, so it does not know how many can no longer connect.", comment: "In the question before a user is blocked."))
        if peers.names?.isEmpty == false {
            sentences.append(LocalizedStringResource("After unblocking, someone has to sign in again on each peer of this user.", comment: "In the question before a user is blocked, after the number of peers that can no longer connect."))
        }
        if peers.mayHaveThisDevice { sentences.append(unknownDevice) }
        return ChangeWarning(
            title: LocalizedStringResource("Block \(name)?", comment: "Title of a question. The placeholder is the name of a user. If your language adds an ending to names, a noun before the name is fine, for example 'Block the user %@?'."),
            consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: peers.hasThisDevice ? PeerQuestions.lockoutOfOne : nil,
            actionTitle: UserAction.block.title,
            perform: perform
        )
    }

    static func unblock(_ user: User, perform: @escaping () async -> Void) -> ChangeWarning {
        let name = user.displayName.withBreakPoints
        return ChangeWarning(
            title: LocalizedStringResource("Unblock \(name)?", comment: "Title of a question. The placeholder is the name of a user. If your language adds an ending to names, a noun before the name is fine, for example 'Unblock the user %@?'."),
            consequence: LocalizedStringResource("\(name) can use this network again. Someone has to sign in on the peers of this user again before these can connect.", comment: "Text of the question before a user is unblocked. The placeholder is the name of the user. 'These' are the peers."),
            selfLockout: nil,
            actionTitle: UserAction.unblock.title,
            perform: perform
        )
    }

    // MARK: Deleting

    static func reject(_ user: User, perform: @escaping () async -> Void) -> ChangeWarning {
        ChangeWarning(
            title: LocalizedStringResource("Reject \(user.displayName.withBreakPoints)?", comment: "Title of a question. The placeholder is the name of a user who waits for approval. If your language adds an ending to names, a noun before the name is fine, for example 'Reject the user %@?'."),
            consequence: LocalizedStringResource("This deletes the user. If the login of this person still works, the person may come back and wait for approval again.", comment: "Text of the question before a user who waits for approval is rejected. The login is the account at the login service, with which somebody signs in to NetBird."),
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
                ? LocalizedStringResource("\(name) will no longer be able to use this network. The access tokens of this user stop working.", comment: "In the question before a service user is deleted. The placeholder is the name of this service user, a user for programs.")
                : LocalizedStringResource("\(name) will no longer be able to use this network.", comment: "In the question before a user is blocked or deleted. The placeholder is their name."),
        ]
        if let names = peers.names, !names.isEmpty {
            sentences.append(LocalizedStringResource("\(names.count) peers are deleted too: \(PeerQuestions.names(names)).", comment: "In the question before a user is deleted. The first placeholder is a number, the second the names of their peers."))
        }
        if !isService {
            sentences += doubts(peers, unread: LocalizedStringResource("Carnelian could not read the peers, so it does not know how many are deleted too.", comment: "In the question before a user is deleted."))
            if peers.mayHaveThisDevice { sentences.append(unknownDevice) }
            sentences.append(LocalizedStringResource("If the login of this person still works, the person may come back as a new user.", comment: "In the question before a user is deleted. The login is the account at the login service, with which somebody signs in to NetBird."))
        }
        return ChangeWarning(
            title: LocalizedStringResource("Delete the user “\(name)”?", comment: "Title of a question. The placeholder is the name of a user."),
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

    /// The groups that a change takes off a user.
    struct RemovedGroups {
        /// Without All, which every new peer joins anyway.
        let names: [String]
        let hasAll: Bool
        /// Those that are no longer on the server. No peer joins or leaves them.
        let goneCount: Int

        var movesPeers: Bool { hasAll || !names.isEmpty }
    }

    /// `movesPeers` is the setting of the account, nil if it could not be read.
    static func save(
        _ user: User, risks: Risks, removed: RemovedGroups, movesPeers: Bool?, peers: UserPeers, perform: @escaping () async -> Void
    ) -> ChangeWarning {
        let name = user.displayName.withBreakPoints
        var sentences: [LocalizedStringResource] = []
        if risks.makesOwner {
            sentences.append(LocalizedStringResource("\(name) becomes the Owner of this network, and you become an Admin. Only the new Owner can give the role back to you.", comment: "In the question before a user is saved. The user of the app gives the role Owner to somebody else. The placeholder is the name of that user. 'Owner' and 'Admin' are roles, write them like the labels of the roles."))
        }
        if let roles = risks.lowersRole {
            let (old, new) = (String(localized: UserRole.title(roles.old ?? "")), String(localized: UserRole.title(roles.new)))
            sentences.append(LocalizedStringResource("The role changes from \(old) to \(new), so this user may be able to see and change less in NetBird than before.", comment: "In the question before a user is saved. The placeholders are roles, for example Admin and Auditor. The possibility is meant, not a ban."))
        }
        if !removed.names.isEmpty {
            sentences.append(LocalizedStringResource("New peers of this user no longer join \(removed.names.count) groups: \(PeerQuestions.names(removed.names)).", comment: "In the question before a user is saved. The first placeholder is a number, the second the names of the groups."))
        }
        if removed.hasAll {
            sentences.append(LocalizedStringResource("The group All is taken off this user’s auto-assigned groups. New peers still join All by themselves.", comment: "In the question before a user is saved. 'All' is the name of a NetBird group, do not translate it."))
        }
        // Without a peer nobody stays or leaves.
        let movesSome = removed.movesPeers && !peers.isEmpty, mayLeave = movesSome && movesPeers != false
        if movesSome { sentences += leaving(onlyAll: removed.names.isEmpty, isOne: removed.names.count == 1 && !removed.hasAll, movesPeers: movesPeers) }
        if mayLeave, peers.mayHaveThisDevice {
            sentences.append(unknownDevice)
        }
        if removed.goneCount > 0 {
            sentences.append(LocalizedStringResource("\(removed.goneCount) groups that no longer exist are taken off this user.", comment: "In the question before a user is saved. The placeholder is a number of auto-assigned groups that somebody has deleted."))
        }
        return ChangeWarning(
            title: LocalizedStringResource("Save the changes to the user “\(name)”?", comment: "Title of a question. The placeholder is the name of a user."),
            consequence: LocalizedStringResource(paragraphs: sentences),
            selfLockout: mayLeave && peers.hasThisDevice ? PeerQuestions.lockoutOfOne : nil,
            actionTitle: LocalizedStringResource("Save changes", comment: "Button that sends confirmed changes to the server."),
            perform: perform
        )
    }

    /// What removed groups mean for the peers the user already has.
    private static func leaving(onlyAll: Bool, isOne: Bool, movesPeers: Bool?) -> [LocalizedStringResource] {
        let loseAccess = LocalizedStringResource("These peers lose the access that policies give them only through this group. After that they may be unable to reach any other peer.", comment: "In the question before a user is saved, after the sentence that the peers of this user leave the group All or another one. 'They' are these peers. The possibility is meant, not a ban.")
        let mayLoseAccess = LocalizedStringResource("If these peers leave, they lose the access that policies give them only through this group. After that they may be unable to reach any other peer.", comment: "In the question before a user is saved, after the sentence that the peers of this user may leave the group All or another one. 'They' are these peers. The possibility is meant, not a ban.")
        return switch (movesPeers, onlyAll) {
        case (true?, true): [
            LocalizedStringResource("The peers this user already has leave the group All.", comment: "In the question before a user is saved, after 'The group All is taken off'. 'All' is the name of a NetBird group, do not translate it."),
            loseAccess,
        ]
        case (false?, true): [LocalizedStringResource("The peers this user already has stay in the group All.", comment: "In the question before a user is saved, after 'The group All is taken off'. 'All' is the name of a NetBird group, do not translate it.")]
        case (nil, true): [
            LocalizedStringResource("The peers this user already has may leave the group All. Carnelian could not read the network setting that decides this.", comment: "In the question before a user is saved, after 'The group All is taken off'. 'May' is a possibility: a setting of the NetBird account decides. 'All' is the name of a NetBird group, do not translate it."),
            mayLoseAccess,
        ]
        case (true?, false) where isOne: [LocalizedStringResource("The peers this user already has leave this group too.", comment: "In the question before a user is saved, after the one auto-assigned group that is removed."), loseAccess]
        case (false?, false) where isOne: [LocalizedStringResource("The peers this user already has stay in this group.", comment: "In the question before a user is saved, after the one auto-assigned group that is removed.")]
        case (nil, false) where isOne: [
            LocalizedStringResource("The peers this user already has may leave this group too. Carnelian could not read the network setting that decides this.", comment: "In the question before a user is saved, after the one auto-assigned group that is removed. 'May' is a possibility: a setting of the NetBird account decides."),
            mayLoseAccess,
        ]
        case (true?, false): [
            LocalizedStringResource("The peers this user already has leave these groups too.", comment: "In the question before a user is saved, after the auto-assigned groups that are removed."),
            LocalizedStringResource("These peers lose the access that policies give them only through these groups. After that they may be unable to reach any other peer.", comment: "In the question before a user is saved, after the sentence that the peers of this user leave these groups. 'They' are these peers. The possibility is meant, not a ban."),
        ]
        case (false?, false): [LocalizedStringResource("The peers this user already has stay in these groups.", comment: "In the question before a user is saved, after the auto-assigned groups that are removed.")]
        case (nil, false): [
            LocalizedStringResource("The peers this user already has may leave these groups too. Carnelian could not read the network setting that decides this.", comment: "In the question before a user is saved, after the auto-assigned groups that are removed. 'May' is a possibility: a setting of the NetBird account decides."),
            LocalizedStringResource("If these peers leave, they lose the access that policies give them only through these groups. After that they may be unable to reach any other peer.", comment: "In the question before a user is saved, after the sentence that the peers of this user may leave these groups. 'They' are these peers. The possibility is meant, not a ban."),
        ]
        }
    }
}
