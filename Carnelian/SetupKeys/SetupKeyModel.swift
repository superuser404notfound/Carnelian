import Foundation
import NetBirdKit
import Observation

/// What is left to say after a change to a setup key did not go through as wanted.
struct SetupKeyNotice {
    enum Subject {
        case groups, revocation, deletion
    }

    let subject: Subject
    let error: APIError
    /// Whether the page shows what the server had afterwards.
    let isReloaded: Bool

    private var isUnknown: Bool {
        switch error {
        case .outcomeUnknown: true
        // The server may have done it all the same.
        case .serverFailure: !isReloaded && subject != .groups
        case .notFound: !isReloaded
        default: false
        }
    }

    var title: LocalizedStringResource {
        if isUnknown { return ErrorText(.outcomeUnknown).title }
        return switch subject {
        case .groups: GroupsView.notLoaded
        case .revocation: LocalizedStringResource("The setup key was not revoked", comment: "Error title. The reason follows.")
        case .deletion: LocalizedStringResource("The setup key was not deleted", comment: "Error title. The reason follows.")
        }
    }

    /// `rights` are the current ones of the page.
    func sentences(_ rights: SetupKeyRights) -> [LocalizedStringResource] {
        if isUnknown {
            return [isReloaded
                ? LocalizedStringResource("The server did not confirm the change. This page shows what it has now.", comment: "Notice on the page of a user, a group or a setup key after a change or a deletion.")
                : LocalizedStringResource("The server did not confirm the change, so it may have worked or not. Carnelian could not load the setup key again, so this page may show old values.", comment: "Notice on the page of a setup key after a change or a deletion.")]
        }
        switch error {
        case .rejected:
            let reason = quote == nil ? [] : [LocalizedStringResource("The server gave this reason:", comment: "Below a title such as 'The group was not deleted'. The server's own words follow.")]
            return (subject == .revocation ? [Self.wayOut(rights)] : []) + reason
        // The standard text blames a proxy, but the app sends nothing for a key that is not whole.
        case .unexpectedResponse where subject == .revocation:
            return [LocalizedStringResource("Carnelian could not check the setup key, so it changed nothing. Try again.", comment: "Below 'The setup key was not revoked'.")]
        case .notFound: return [LocalizedStringResource("The server did not find the setup key, although it is still in the list. Try again.", comment: "Below 'The setup key was not revoked' or 'The setup key was not deleted'.")]
        default: return [ErrorText(error).advice]
        }
    }

    /// The server takes the groups along with every change, and only deleting goes without them.
    private static func wayOut(_ rights: SetupKeyRights) -> LocalizedStringResource {
        rights.deletes
            ? LocalizedStringResource("The server changes no setup key that has the auto-assigned group All or one that is gone. If that is the reason, delete the setup key instead. It stops working then too.", comment: "Below 'The setup key was not revoked'. 'All' is the name of a NetBird group, do not translate it.")
            : LocalizedStringResource("The server changes no setup key that has the auto-assigned group All or one that is gone. If that is the reason, somebody who may delete setup keys has to delete it instead. It stops working then too.", comment: "Below 'The setup key was not revoked', if the user of the app may not delete setup keys. 'All' is the name of a NetBird group, do not translate it.")
    }

    var quote: String? { isUnknown ? nil : ErrorText(error).quote }
}

/// An auto-assigned group on the page of a setup key.
struct SetupKeyGroup: Identifiable, Equatable {
    let id: NetBirdGroup.ID
    /// The ID stands in for a group that is not in the list. Then there is no page to open either.
    let name: String
    let isListed: Bool
}

/// The page of one setup key.
@Observable final class SetupKeyModel {
    let id: SetupKey.ID
    /// The open form. What it leaves to say stays on the page, however it was closed.
    var editing: SetupKeyGroupsModel? {
        didSet { if editing == nil, let notice = oldValue?.closingNotice { show(notice) } }
    }
    /// It speaks about the list from when it came up. Every newer one, wherever it was loaded, ends it.
    var notice: SetupKeyNotice? { shown?.version == keys.version ? shown?.notice : nil }
    private var shown: (version: Int, notice: SetupKeyNotice)?
    /// Counts the notices, because the same one can come up again.
    private(set) var noticeCount = 0
    private(set) var isDeleted = false
    /// What the form needs is on its way.
    private(set) var isPreparing = false

    @ObservationIgnored private let keys: SetupKeyStore
    @ObservationIgnored private let groupStore: GroupStore
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges

    /// The session itself is not kept. Read-only mode can change while the page is open, and then this one is old.
    init(id: SetupKey.ID, keys: SetupKeyStore, groups: GroupStore, session: ServerSession) {
        self.id = id
        self.keys = keys
        groupStore = groups
        reads = session.reads
        changes = session.changes
    }

    /// Nil also when somebody else deleted it.
    var key: SetupKey? { keys.list?.items.first { $0.id == id } }

    /// By name. Nil if the server did not send them.
    var groups: [SetupKeyGroup]? {
        let known = Dictionary((groupStore.list?.items ?? []).map { ($0.id, $0.displayName) }) { first, _ in first }
        return key?.autoGroupIDs.map { ids in
            Set(ids).map { SetupKeyGroup(id: $0, name: known[$0] ?? $0, isListed: known[$0] != nil) }
                .sorted { $0.name.isListed(before: $1.name) ?? ($0.id < $1.id) }
        }
    }

    var groupsNote: LocalizedStringResource? { UserDetailModel.note(onIDs: key?.autoGroupIDs, groupStore) }

    func refresh() async {
        await keys.load()
        await groupStore.load()
    }

    private func show(_ notice: SetupKeyNotice) {
        shown = (keys.version, notice)
        noticeCount += 1
    }

    // MARK: What the user may do

    /// `session` is always the current one of the page, here and below.
    func offersRevoking(_ session: ServerSession) -> Bool {
        guard let key else { return false }
        return SetupKeyRights(session).changes && key.isEditable && key.isRevoked == false
    }

    /// The groups. The form needs their list.
    func offersEditing(_ session: ServerSession) -> Bool { offersRevoking(session) && session.allows(.read, .groups) }
    func offersDeleting(_ session: ServerSession) -> Bool { key != nil && SetupKeyRights(session).deletes }

    // MARK: Editing

    func edit(_ session: ServerSession) async {
        guard !isPreparing, editing == nil, offersEditing(session) else { return }
        isPreparing = true
        defer { isPreparing = false }
        if await !keys.load(), let notice, !notice.isReloaded {
            // With the old values, the form would take the user's own change for somebody else's.
            show(notice)
            return
        }
        guard await groupStore.load() else {
            if !reads.isOver, let problem = groupStore.problem { show(SetupKeyNotice(subject: .groups, error: problem, isReloaded: true)) }
            return
        }
        guard !reads.isOver, let key, offersEditing(session) else { return }
        editing = SetupKeyGroupsModel(key: key, keys: keys, groups: groupStore, session: session)
    }

    func finishEditing() { editing = nil }

    // MARK: Revoking and deleting

    func revokeWarning(_ session: ServerSession) -> ChangeWarning? {
        guard let key, offersRevoking(session) else { return nil }
        return SetupKeyQuestions.revoke(key) { [self] in
            await changes.run(.setupKeyRevocation, isShown: { [reads] in !reads.isOver }) { await revoke(key, with: keys.repository.limited(by: $0)) }
        }
    }

    func deleteWarning(_ session: ServerSession) -> ChangeWarning? {
        guard let key, offersDeleting(session) else { return nil }
        return SetupKeyQuestions.delete(key) { [self] in
            await changes.run(.setupKeyDeletion, isShown: { [reads] in !reads.isOver }) {
                await delete(with: keys.repository.limited(by: $0))
                return isDeleted
            }
        }
    }

    /// True if it is revoked.
    private func revoke(_ key: SetupKey, with repository: SetupKeyRepository) async -> Bool {
        let problem: APIError
        do throws(APIError) {
            switch try await repository.revoke(key) {
            case .saved(let revoked):
                // Even if the list cannot be loaded now.
                keys.add(revoked)
                await keys.load()
                return true
            case .outcomeUnknown(let current):
                if let current { keys.add(current) }
                if current?.isRevoked == true { return true }
                // The key itself came, and that is what the page shows, with or without a new list.
                if current != nil {
                    show(SetupKeyNotice(subject: .revocation, error: .outcomeUnknown, isReloaded: true))
                    return false
                }
                problem = .outcomeUnknown
            case .refused(let error): problem = error
            case .conflict: problem = .unexpectedResponse
            }
        } catch {
            problem = error
        }
        let isReloaded = await keys.load()
        if isReloaded, self.key?.isRevoked == true { return true }
        // Gone, which the page says by itself.
        if isReloaded, self.key == nil { return false }
        show(SetupKeyNotice(subject: .revocation, error: problem, isReloaded: isReloaded))
        return false
    }

    private func delete(with repository: SetupKeyRepository) async {
        let problem: APIError
        do throws(APIError) {
            try await repository.delete(id: id)
            isDeleted = true
            keys.forget(id)
            reads.forgetUnseen(id)
            await keys.load()
            return
        } catch {
            problem = error
        }
        // It may be gone all the same, or somebody else was faster. Only the list can tell.
        let isReloaded = await keys.load()
        let isListed = isReloaded ? keys.list?.has(id) : nil
        isDeleted = isListed == false
        if !isDeleted { show(SetupKeyNotice(subject: .deletion, error: problem, isReloaded: isListed != nil)) }
    }
}

/// The questions before a setup key is revoked or deleted.
enum SetupKeyQuestions {
    static let revokeTitle = LocalizedStringResource("Revoke setup key", comment: "Button that switches a setup key off for good. 'Setup key' is a NetBird term.")
    static let deleteTitle = LocalizedStringResource("Delete setup key", comment: "Button that deletes a setup key. 'Setup key' is a NetBird term.")
    private static let peersStay = LocalizedStringResource("Peers that were added with it stay in your network.", comment: "In the question before a setup key is revoked or deleted. 'Peer' is a NetBird term.")

    static func revoke(_ key: SetupKey, perform: @escaping () async -> Void) -> ChangeWarning {
        ChangeWarning(
            title: LocalizedStringResource("Revoke the setup key “\(key.displayName.withBreakPoints)”?", comment: "Title of a question. The placeholder is the name of a setup key."),
            consequence: LocalizedStringResource(paragraphs: [
                LocalizedStringResource("This is final. Nobody can add a device with this key any more, and it cannot be switched on again.", comment: "In the question before a setup key is revoked."),
                peersStay,
            ]),
            selfLockout: nil, actionTitle: revokeTitle, perform: perform
        )
    }

    static func delete(_ key: SetupKey, perform: @escaping () async -> Void) -> ChangeWarning {
        ChangeWarning(
            title: LocalizedStringResource("Delete the setup key “\(key.displayName.withBreakPoints)”?", comment: "Title of a question. The placeholder is the name of a setup key."),
            consequence: LocalizedStringResource(paragraphs: [
                LocalizedStringResource("Nobody can add a device with this key any more. This cannot be undone.", comment: "In the question before a setup key is deleted."),
                peersStay,
            ]),
            selfLockout: nil, actionTitle: deleteTitle, perform: perform
        )
    }
}
