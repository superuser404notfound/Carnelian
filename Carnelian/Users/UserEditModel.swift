import Foundation
import NetBirdKit
import Observation

/// One showing of the form for a user. It ends with a report once something may have changed on the server.
@Observable final class UserEditModel: Identifiable {
    /// What the server has of the changes that were sent.
    enum Saved: Equatable {
        case nothing
        /// Some of them, also from an earlier attempt, but not all.
        case some
        /// Only a fresh look can settle it.
        case unknown
    }

    /// Nil leaves the field alone.
    struct Change: Equatable {
        var role: String?
        var groups: Set<NetBirdGroup.ID>?
    }

    var role: String
    /// Also those that the form does not offer. They stay, unless the user takes away the bad ones.
    var autoGroupIDs: Set<NetBirdGroup.ID>

    /// Somebody else changed these fields too, so this attempt sent nothing. The user picks a side for each.
    /// What an earlier attempt saved, `saved` says.
    private(set) var conflicts: [FieldConflict] = []
    /// By the name of the field.
    var keepsOwn: [String: Bool] = [:]
    /// Why the last attempt did not get through. What is on the server now, only `saved` says.
    private(set) var problem: APIError?
    private(set) var saved = Saved.nothing
    private(set) var isSaving = false
    /// Counts the attempts that left the form open, because two can end the same way.
    private(set) var attemptCount = 0
    /// Counts those of them that have something to show.
    private(set) var noticeCount = 0
    /// Counts the attempts that stopped for a new question: the look at the server found that something is taken away only now.
    private(set) var questionCount = 0
    /// Not nil once the form has nothing left to do.
    private(set) var report: UserSaveReport?

    /// The own role cannot be changed.
    @ObservationIgnored let isOwnUser: Bool
    /// For the choice, by name and without All, which the server refuses here. Nil if the groups could not be read.
    @ObservationIgnored let groups: [NetBirdGroup]?
    /// Why they could not. Nil also when the user may not see any.
    @ObservationIgnored let groupsProblem: APIError?
    @ObservationIgnored let skippedGroupsNote: LocalizedStringResource?

    /// What the changes are compared with.
    private(set) var original: User
    /// With All, which the user can have all the same.
    @ObservationIgnored private let knownGroups: [NetBirdGroup]
    @ObservationIgnored private let hasWholeGroupList: Bool
    private var idsOfAll: Set<NetBirdGroup.ID> { Set(knownGroups.filter(\.isAll).map(\.id)) }
    @ObservationIgnored private let me: User?
    @ObservationIgnored private let changesRole: Bool
    @ObservationIgnored private let movesPeers: Bool?
    @ObservationIgnored private let peers: () -> UserPeers
    /// As it was when the form opened.
    @ObservationIgnored private let opened: User
    /// What was sent and not confirmed. If the server has it, that is not somebody else's change.
    @ObservationIgnored private var sent = Change()
    /// What a look at the server found of that, in all attempts together and compared with how the form opened.
    @ObservationIgnored private var found = Change()
    /// The look at the server found something new to ask. `questionCount` says so only once a yes can be taken.
    @ObservationIgnored private var asksAgain = false
    /// Whether the last reload brought the page behind the form something new.
    @ObservationIgnored private var isReloaded = true
    @ObservationIgnored private let repository: UserRepository
    @ObservationIgnored private let changes: ConfirmedChanges
    /// Whether the page is still there. After a lock nobody sees the report.
    @ObservationIgnored private let isShown: () -> Bool
    @ObservationIgnored private let keep: (User) -> Void
    @ObservationIgnored private let reload: () async -> ModelList<User>?

    /// `movesPeers` is the setting of the account, nil if it could not be read. `peers` are the user's
    /// as the app knows them at the moment. `keep` gets the user as the server
    /// confirmed them. `reload` gives all users as the server has them now, or nil if it did not answer or the session is over.
    init(
        user: User,
        me: User?,
        rights: UserRights,
        groups: ModelList<NetBirdGroup>?,
        groupsProblem: APIError? = nil,
        movesPeers: Bool? = nil,
        peers: @escaping () -> UserPeers,
        repository: UserRepository,
        changes: ConfirmedChanges = ConfirmedChanges(),
        isShown: @escaping () -> Bool = { true },
        keep: @escaping (User) -> Void = { _ in },
        reload: @escaping () async -> ModelList<User>? = { nil }
    ) {
        original = user
        opened = user
        role = user.role ?? ""
        autoGroupIDs = Set(user.autoGroupIDs ?? [])
        self.me = me
        isOwnUser = me?.id == user.id
        changesRole = rights.changesRole
        knownGroups = groups?.items ?? []
        hasWholeGroupList = groups?.skipped == 0
        self.groups = groups.map { list in
            list.items.filter { !$0.isAll }.sorted { $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id) }
        }
        self.groupsProblem = groups == nil ? groupsProblem : nil
        skippedGroupsNote = groups?.skippedNote
        self.movesPeers = movesPeers
        self.peers = peers
        self.repository = repository
        self.changes = changes
        self.isShown = isShown
        self.keep = keep
        self.reload = reload
    }

    /// The peers show their groups, and a change here can move them. Not tied to a page: it holds the form, and both hold
    /// the data of a session that may be over.
    static func reload(_ users: UserStore, _ peers: PeerStore) -> () async -> ModelList<User>? {
        {
            guard await users.load() else { return nil }
            await peers.load()
            return users.list
        }
    }

    // MARK: What the form offers

    /// Empty if the role cannot be changed here. The current one is always in it.
    var roles: [String] {
        guard changesRole else { return [] }
        let offered = UserRole.offered(for: original, isServiceUser: original.isServiceUser == true, me: me)
        // Picked from a conflict or left over from before one.
        return offered.contains(role) ? offered : [role] + offered
    }

    /// The user has the group All. The server takes no change with it, but only the user of the app can decide what to do.
    var keepsAll: Bool { !shownGroupIDs.isDisjoint(with: idsOfAll) }
    /// Groups of the user that are gone. If the list of groups is not whole, all that are not in it, and they may be there.
    var unknownGroupCount: Int {
        guard groups != nil else { return 0 }
        return hasWholeGroupList ? shownGroupIDs.intersection(goneGroupIDs).count : shownGroupIDs.subtracting(knownGroups.map(\.id)).count
    }
    /// The server still has the bad ones, whatever the switch says. So the notices about them stay, and the switch in its place.
    private var shownGroupIDs: Set<NetBirdGroup.ID> { autoGroupIDs.union(badGroupIDs) }

    /// Groups of the user that the server takes in no change: All, and those that are gone. Also those that somebody else took away and
    /// that the user keeps. Empty if the list of groups is not
    /// whole, because then an unknown one may be there all the same.
    var badGroupIDs: Set<NetBirdGroup.ID> {
        guard hasWholeGroupList else { return [] }
        return Set(original.autoGroupIDs ?? []).union(autoGroupIDs).intersection(idsOfAll.union(goneGroupIDs))
    }
    /// The list is as old as the form. A group that came to the user later can be newer than the list.
    private var goneGroupIDs: Set<NetBirdGroup.ID> { hasWholeGroupList ? Set(opened.autoGroupIDs ?? []).subtracting(knownGroups.map(\.id)) : [] }

    var badGroupNames: [String] { groupNames(badGroupIDs) }
    /// A deleted group has no name any more.
    var showsBadGroupID: Bool { !badGroupIDs.isDisjoint(with: goneGroupIDs) }

    var removesBadGroups: Bool {
        get { !badGroupIDs.isEmpty && autoGroupIDs.isDisjoint(with: badGroupIDs) }
        set { if newValue { autoGroupIDs.subtract(badGroupIDs) } else { autoGroupIDs.formUnion(badGroupIDs) } }
    }

    /// With a name if the app knows one.
    func groupNames(_ ids: Set<NetBirdGroup.ID>) -> [String] { UserDetailModel.groupNames(ids, in: knownGroups) }

    // MARK: Changes

    /// Only what the user changed.
    var change: Change {
        Change(
            role: changesRole && role != original.role ? role : nil,
            groups: groups != nil && autoGroupIDs != Set(original.autoGroupIDs ?? []) ? autoGroupIDs : nil
        )
    }

    private static func edits(_ change: Change) -> [String: JSONValue] {
        var edits: [String: JSONValue] = [:]
        edits["role"] = change.role.map(JSONValue.string)
        edits["auto_groups"] = change.groups.map { .array($0.sorted().map(JSONValue.string)) }
        return edits
    }

    var hasChanges: Bool { change != Change() }

    var canSave: Bool {
        guard !isSaving else { return false }
        // While the result is unknown, going back to the old values can be a change, too. Saving finds out.
        return conflicts.isEmpty ? hasChanges || saved == .unknown : conflicts.allSatisfy { keepsOwn[$0.field] != nil }
    }

    // MARK: Asking

    private var risks: UserQuestions.Risks {
        let change = change
        var risks = UserQuestions.Risks()
        if let new = change.role {
            risks.makesOwner = new == UserRole.owner
            if UserRole.isLower(new, than: original.role) { risks.lowersRole = .init(old: original.role, new: new) }
        }
        if let groups = change.groups { risks.removes = Set(original.autoGroupIDs ?? []).subtracting(groups) }
        return risks
    }

    /// The question before `save()`, or nil if nothing in the changes takes something away. The question is always a new one.
    func warning() -> ChangeWarning? {
        let risks = risks
        guard !risks.isEmpty else { return nil }
        let gone = risks.removes.intersection(goneGroupIDs)
        let removed = UserQuestions.RemovedGroups(
            names: groupNames(risks.removes.subtracting(idsOfAll).subtracting(gone)), hasAll: !risks.removes.isDisjoint(with: idsOfAll), goneCount: gone.count
        )
        return UserQuestions.save(original, risks: risks, removed: removed, movesPeers: movesPeers, peers: peers()) { [self] in await save() }
    }

    /// Takes over the chosen sides. Afterwards the changes are compared with what the other person saved, so a third
    /// change in the meantime is a conflict again and not overwritten.
    func resolve() {
        guard canSave, !conflicts.isEmpty else { return }
        for conflict in conflicts {
            setOriginal(conflict.field, conflict.theirs)
            guard keepsOwn[conflict.field] == false else { continue }
            if conflict.field == "role" { role = original.role ?? "" } else { autoGroupIDs = Set(original.autoGroupIDs ?? []) }
        }
        conflicts = []
        keepsOwn = [:]
    }

    private func setOriginal(_ field: String, _ value: JSONValue?) {
        guard case .object(var raw) = original.raw else { return }
        raw[field] = value
        if let user = User(raw: .object(raw)) { original = user }
    }

    // MARK: Saving

    /// Goes through to the end, also when the app locks meanwhile. Only the reload is a read and may bring nothing.
    func save() async {
        guard !isSaving, report == nil, conflicts.isEmpty else { return }
        isSaving = true
        asksAgain = false
        problem = nil
        let mayPageBeOld = saved == .unknown || !isReloaded
        await changes.run(.user, isShown: isShown) { deadline in
            await send(with: repository.limited(by: deadline))
            if problem?.meansAnOldPage == true { isReloaded = false }
            // The page behind the form has not seen yet what an earlier attempt did, even if nothing is left of it.
            if report == nil, mayPageBeOld || problem?.meansAnOldPage == true, !isReloaded { isReloaded = await reload() != nil }
            return report?.isDone == true
        }
        isSaving = false
        guard report == nil else { return }
        if asksAgain { questionCount += 1 }
        attemptCount += 1
        if hasNotice { noticeCount += 1 }
    }

    private func send(with repository: UserRepository) async {
        if saved == .unknown {
            let asked = risks
            do throws(APIError) {
                let now = try await repository.users()
                isReloaded = false
                guard settle(with: now) else { throw .unexpectedResponse }
                guard now.items.contains(where: { $0.id == original.id }) else { throw .notFound }
            } catch {
                problem = error
                return
            }
            // Something is taken away only now, for example a role that was saved before. The user was not asked about that.
            guard asked.covers(risks) else {
                asksAgain = true
                return
            }
        }

        let change = change
        do throws(APIError) {
            switch try await repository.save(original, edits: Self.edits(change), overwrite: false) {
            case .saved(let user):
                // Even if the list cannot be loaded now.
                keep(user)
                report = UserSaveReport(result: .saved, isReloaded: await reload() != nil)
            case .conflict(let found):
                conflicts = found
                // The server's data did not fit the form, and it does not say which part.
                if found.isEmpty { problem = .unexpectedResponse }
            case .outcomeUnknown: report = UserSaveReport(result: .unknown, isReloaded: await reload() != nil)
            case .refused(let error): await lookAfterRefusal(of: change, error)
            }
        } catch {
            problem = error
        }
    }

    /// The server can fail after it saved.
    private func lookAfterRefusal(of change: Change, _ error: APIError) async {
        sent = change
        saved = .unknown
        let now = await reload()
        isReloaded = now != nil
        if let now, settle(with: now), !hasChanges, now.items.contains(where: { $0.id == original.id }) {
            report = UserSaveReport(result: .saved, isReloaded: true)
            return
        }
        problem = error
    }

    /// Takes over what was sent and is on the server, and says so in `saved`. Anything else that is new there stays a conflict.
    /// False if the list does not show enough to compare everything. What is left stays unknown then.
    private func settle(with list: ModelList<User>) -> Bool {
        if let now = list.items.first(where: { $0.id == original.id }) {
            if let role = sent.role, let current = now.role {
                if role == current {
                    setOriginal("role", .string(role))
                    found.role = role == opened.role ? nil : role
                }
                sent.role = nil
            }
            if let groups = sent.groups, let current = now.autoGroupIDs {
                if groups == Set(current) {
                    setOriginal("auto_groups", .array(current.map(JSONValue.string)))
                    found.groups = groups == Set(opened.autoGroupIDs ?? []) ? nil : groups
                }
                sent.groups = nil
            }
        } else if list.skipped == 0 {
            // Gone, so nothing is left that could be saved. Otherwise it may be an entry that could not be read.
            sent = Change()
        }
        guard sent == Change() else { return false }
        saved = found == Change() ? .nothing : .some
        return true
    }

    // MARK: What is left to say

    var hasNotice: Bool { problem != nil || !conflicts.isEmpty || saved != .nothing }

    /// Above the form.
    var noticeTitle: LocalizedStringResource {
        switch saved {
        case .nothing: LocalizedStringResource("Nothing was saved", comment: "Error title above a form. The reason follows.")
        case .some: UserSaveReport.savedInPart
        case .unknown: LocalizedStringResource("The change may not have been saved completely.", comment: "Title of a notice after a change to a peer, a user, a group, a setup key or a policy.")
        }
    }

    /// Below it.
    var reason: (text: LocalizedStringResource, quote: String?)? { problem.map { UserFailure.reason($0) } }

    /// For the page behind the form once it is closed. Nil if there is nothing to say.
    var closingReport: UserSaveReport? {
        if let report { return report }
        return switch saved {
        // The page says itself that the latest load failed. But no new form may open with old values.
        case .nothing: isReloaded ? nil : UserSaveReport(result: .nothing, isReloaded: false)
        case .some: UserSaveReport(result: .inPart, isReloaded: isReloaded)
        case .unknown: UserSaveReport(result: .unknown, isReloaded: isReloaded)
        }
    }
}

/// What is left to say after something was sent.
struct UserSaveReport: Equatable {
    enum Result {
        case saved
        /// Some of the changes are on the server, and the form was closed before the rest was.
        case inPart
        case unknown
        /// Only for a page that may be old.
        case nothing
        case invited
        /// The server did not confirm that the invitation went out.
        case maybeInvited
    }

    var result: Result
    /// Whether the page shows what the server had afterwards.
    var isReloaded: Bool

    /// Everything worked as wanted.
    var isDone: Bool { result == .saved || result == .invited }

    /// The page has nothing to say about it.
    var isEmpty: Bool { result == .nothing || result == .saved && isReloaded }

    static let savedInPart = LocalizedStringResource("Only some of your changes were saved", comment: "Title of a notice after a change to a user, a group or a policy.")

    var title: LocalizedStringResource {
        switch result {
        case .saved: LocalizedStringResource("The change was saved", comment: "Title of a note after a change to a peer or a user worked.")
        case .inPart: Self.savedInPart
        case .unknown, .maybeInvited, .nothing: ErrorText(.outcomeUnknown).title
        case .invited: LocalizedStringResource("Invitation sent again", comment: "Title of a notice on the page of an invited user, also of a note after unlocking the app.")
        }
    }

    var sentences: [LocalizedStringResource] {
        switch (result, isReloaded) {
        case (.invited, _): [LocalizedStringResource("The server says that it sent the invitation again.", comment: "Notice on the page of an invited user.")]
        case (.maybeInvited, _): [LocalizedStringResource("The server did not confirm it, so the invitation may have been sent again or not.", comment: "Notice on the page of an invited user. 'It' is that the invitation was sent.")]
        case (.inPart, true): [LocalizedStringResource("This page shows what the server has now.", comment: "Notice on the page of a user or a group, after a change that was only saved in part.")]
        case (.unknown, true): [LocalizedStringResource("The server did not confirm the change. This page shows what it has now.", comment: "Notice on the page of a user, a group or a setup key after a change or a deletion.")]
        case (.unknown, false): [LocalizedStringResource("The server did not confirm the change, so it may have worked or not. Carnelian could not load the user again, so this page may show old values.", comment: "Notice on the page of a user after a change or a deletion.")]
        case (.saved, false), (.inPart, false), (.nothing, false): [LocalizedStringResource("Carnelian could not load the user again, so this page may show old values.", comment: "Notice on the page of a user, after a change that was saved or saved in part.")]
        case (.saved, true), (.nothing, true): []
        }
    }
}
