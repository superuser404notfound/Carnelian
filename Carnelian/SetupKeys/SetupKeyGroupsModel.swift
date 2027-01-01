import Foundation
import NetBirdKit
import Observation

/// One showing of the form for the auto-assigned groups of a setup key, the only thing the server changes apart from revoking.
@Observable final class SetupKeyGroupsModel: Identifiable {
    /// Why the last attempt did not get through.
    enum Problem: Equatable {
        /// Nothing can be saved any more.
        case gone, revoked
        /// Chosen groups that the server does not take, or that could not be read. They are not chosen any more.
        case dropped([String])
        /// The app sent nothing and does not know why.
        case unchecked
        case server(APIError)
    }

    var chosen: Set<NetBirdGroup.ID>
    /// Nil until the user has picked.
    var keepsOwn: Bool?
    /// For the choice, by name and without All.
    private(set) var groups: [NetBirdGroup]
    private(set) var skippedGroupsNote: LocalizedStringResource?
    /// What the changes are compared with.
    private(set) var original: SetupKey
    /// Somebody else changed the groups too. Nothing was sent, and the user picks one.
    private(set) var conflict: FieldConflict?
    private(set) var problem: Problem?
    /// The change was sent, and nobody could look what came of it.
    private(set) var isUnclear = false
    private(set) var isSaving = false
    /// The form has nothing left to do.
    private(set) var isDone = false
    /// Counts the attempts that left the form open, because two can end the same way.
    private(set) var attemptCount = 0
    var noticeCount: Int { attemptCount }

    /// The server did not confirm the change, and the form is done with it.
    @ObservationIgnored private var lost: SetupKeyNotice?
    @ObservationIgnored private let keys: SetupKeyStore
    @ObservationIgnored private let groupStore: GroupStore
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges

    /// Both lists have just been loaded.
    init(key: SetupKey, keys: SetupKeyStore, groups: GroupStore, session: ServerSession) {
        original = key
        chosen = Set(key.autoGroupIDs ?? [])
        self.keys = keys
        groupStore = groups
        self.groups = Self.choice(groups.list)
        skippedGroupsNote = groups.list?.skippedNote
        reads = session.reads
        changes = session.changes
    }

    /// The server takes no other ones.
    static func choice(_ groups: ModelList<NetBirdGroup>?) -> [NetBirdGroup] {
        (groups?.items ?? []).filter { !$0.isAll && $0.name != nil }.sorted { $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id) }
    }

    /// By ID if nobody knows the name.
    static func names(of ids: Set<NetBirdGroup.ID>, in groups: [NetBirdGroup]) -> [String] {
        ids.map { id in groups.first { $0.id == id }?.displayName ?? id }.sorted { $0.isListed(before: $1) ?? false }
    }

    static func dropped(_ names: [String]) -> LocalizedStringResource {
        LocalizedStringResource("These groups are gone, are called All by now or could not be read, so they are no longer chosen: \(names.map(\.withBreakPoints).joined(separator: ", ")). Look at the choice before you save again.", comment: "Reason why a setup key or its groups were not saved. The placeholder is a list of group names. 'All' is the name of a NetBird group, do not translate it.")
    }

    var hasChanges: Bool { chosen != Set(original.autoGroupIDs ?? []) }

    var canSave: Bool {
        guard !isSaving, !isDone, problem != .gone, problem != .revoked else { return false }
        return conflict == nil ? hasChanges || isUnclear : keepsOwn != nil
    }

    func groupNames(_ value: JSONValue?) -> [String] {
        guard case .array(let ids)? = value else { return [] }
        return UserDetailModel.groupNames(Set(ids.compactMap { if case .string(let id) = $0 { id } else { nil } }), in: groupStore.list?.items ?? [])
    }

    // MARK: Saving

    /// Goes through to the end, also when the app locks meanwhile.
    func save() async {
        guard canSave else { return }
        isSaving = true
        defer { isSaving = false }
        problem = nil
        if let conflict {
            takeOver(conflict)
            guard hasChanges else {
                // The other one's groups stay. The page behind the form may not have them yet.
                await keys.load()
                isDone = true
                return
            }
        }
        await changes.run(.setupKey, isShown: { [reads] in !reads.isOver }) { deadline in
            await send(with: keys.repository.limited(by: deadline))
            return isDone && lost == nil
        }
        if !isDone { attemptCount += 1 }
    }

    /// Afterwards the choice is compared with what the other person saved, so a third change is a conflict again.
    private func takeOver(_ conflict: FieldConflict) {
        if case .object(var raw) = original.raw {
            raw[conflict.field] = conflict.theirs
            if let key = SetupKey(raw: .object(raw)) { original = key }
        }
        if keepsOwn == false { chosen = Set(original.autoGroupIDs ?? []) }
        (self.conflict, keepsOwn) = (nil, nil)
    }

    private func send(with repository: SetupKeyRepository) async {
        let wanted = chosen
        isUnclear = false
        do throws(APIError) {
            switch try await repository.setGroups(original, to: wanted, overwrite: false) {
            case .saved(let key):
                // Even if the list cannot be loaded now.
                keys.add(key)
                await keys.load()
                isDone = true
            case .conflict(let fields):
                conflict = fields.first
                if conflict == nil { problem = .unchecked }
            case .outcomeUnknown(let current):
                if let current { keys.add(current) }
                let isReloaded = if current == nil { await keys.load() } else { true }
                if !has(wanted) || !isReloaded { lost = SetupKeyNotice(subject: .groups, error: .outcomeUnknown, isReloaded: isReloaded) }
                isDone = true
            case .refused(let error): await look(after: error, sent: wanted)
            }
        } catch {
            switch error {
            case .unexpectedResponse, .notFound: await look(after: error, sent: nil)
            default: problem = .server(error)
            }
        }
    }

    private func has(_ wanted: Set<NetBirdGroup.ID>) -> Bool {
        keys.list?.items.first { $0.id == original.id }?.autoGroupIDs.map(Set.init) == wanted
    }

    /// Finds out what is true now, the key before its groups. `sent` is nil if nothing was.
    private func look(after error: APIError, sent: Set<NetBirdGroup.ID>?) async {
        let areKeysNew = await keys.load(), areGroupsNew = await groupStore.load()
        let isListed = areKeysNew ? keys.list?.has(original.id) : nil
        if isListed == false { return problem = .gone }
        if isListed == true {
            if keys.list?.items.first(where: { $0.id == original.id })?.isRevoked == true { return problem = .revoked }
            // The server can fail after it saved.
            if let sent, has(sent) { return isDone = true }
        }
        // A refusal in the server's own words is an answer. A failure is none.
        if sent != nil, isListed == nil, case .serverFailure = error { isUnclear = true }
        if areGroupsNew {
            let known = groups
            groups = Self.choice(groupStore.list)
            skippedGroupsNote = groupStore.list?.skippedNote
            let gone = chosen.subtracting(groups.map(\.id))
            if !gone.isEmpty {
                chosen.subtract(gone)
                return problem = .dropped(Self.names(of: gone, in: known))
            }
        }
        problem = sent == nil ? .unchecked : .server(error)
    }

    // MARK: What is left to say

    /// For the page behind the form once it is closed.
    var closingNotice: SetupKeyNotice? {
        lost ?? (isUnclear ? SetupKeyNotice(subject: .groups, error: .outcomeUnknown, isReloaded: false) : nil)
    }

    var hasNotice: Bool { problem != nil || conflict != nil }

    var noticeTitle: LocalizedStringResource {
        switch problem {
        case .gone?: SetupKeyView.isGone
        case .revoked?: LocalizedStringResource("This setup key was revoked", comment: "Title of a notice in the form for the groups of a setup key. Somebody else revoked it meanwhile.")
        default: isUnclear
            ? LocalizedStringResource("The change may not have been saved completely.", comment: "Title of a notice after a change to a peer, a user, a group, a setup key or a policy.")
            : LocalizedStringResource("Nothing was saved", comment: "Error title above a form. The reason follows.")
        }
    }

    var reason: (text: LocalizedStringResource, quote: String?)? {
        switch problem {
        case .gone?: (LocalizedStringResource("Someone deleted it meanwhile, so nothing was changed.", comment: "Sentence below 'This setup key is gone', in the form for its groups. 'It' is the setup key."), nil)
        case .revoked?: (LocalizedStringResource("Someone revoked it meanwhile. Carnelian does not change a revoked key, so its groups are as they were.", comment: "Sentences below 'This setup key was revoked', in the form for its groups. 'It' is the setup key."), nil)
        case .dropped(let names)?: (Self.dropped(names), nil)
        case .unchecked?: (LocalizedStringResource("Carnelian could not check the setup key and the groups, so it changed nothing. Try again.", comment: "Reason why the groups of a setup key were not saved."), nil)
        case .server(let error)?:
            ErrorText(error).quote.map { (LocalizedStringResource("The server gave this reason:", comment: "Below a title such as 'The group was not deleted'. The server's own words follow."), $0) } ?? (ErrorText(error).advice, nil)
        case nil: nil
        }
    }
}
