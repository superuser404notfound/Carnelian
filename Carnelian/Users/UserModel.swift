import Foundation
import NetBirdKit
import Observation

/// The users of one session, and the way to change them. It also keeps the invites and the new ones that did not arrive, because
/// the list on screen goes with its area.
final class UserStore {
    let repository: UserRepository
    let lost: LostUserForms
    let invites: InviteStore
    private let records: RecordStore<User>

    init(session: ServerSession) {
        let repository = UserRepository(client: session.client)
        self.repository = repository
        lost = LostUserForms()
        invites = InviteStore(session: session, lost: lost)
        records = RecordStore(session: session, area: .users) { () async throws(APIError) in try await repository.users() }
    }

    var list: ModelList<User>? { records.list }
    var problem: APIError? { records.problem }
    var version: Int { records.version }
    var isLoading: Bool { records.isLoading }
    /// The user of the app, as the latest list has them. Their role can change while the session lasts.
    var me: User? { list?.items.first { $0.isCurrent == true } }

    @discardableResult func load() async -> Bool {
        let hasLoaded = await records.load()
        if hasLoaded, let list { lost.settle(list) }
        return hasLoaded
    }
    /// The list right before something is sent.
    func fetch(with repository: UserRepository) async throws(APIError) -> ModelList<User> {
        let list = try await records.fetch { () async throws(APIError) in try await repository.users() }
        lost.settle(list)
        return list
    }
    /// Also in place of an older entry.
    func add(_ user: User) { records.add(user) }
    func forget(_ id: User.ID) {
        records.forget(id)
        lost.forgetFound(id)
    }
}

/// What can be done with a user right on their page, apart from the form.
enum UserAction: CaseIterable {
    case approve, reject, block, unblock, resend, delete

    var title: LocalizedStringResource {
        switch self {
        case .approve: LocalizedStringResource("Approve", comment: "Button that lets a user in who waits for approval.")
        case .reject: LocalizedStringResource("Reject", comment: "Button that deletes a user who waits for approval.")
        case .block: LocalizedStringResource("Block user", comment: "Button that takes away a user's access. 'User' is an ordinary word here, translate it.")
        case .unblock: LocalizedStringResource("Unblock user", comment: "Button that gives a blocked user their access back. 'User' is an ordinary word here, translate it. It has nothing to do with unlocking the app.")
        case .resend: LocalizedStringResource("Resend the invitation", comment: "Button on the page of a user who was invited and has not signed in yet.")
        case .delete: LocalizedStringResource("Delete user", comment: "Button that deletes a user on the server. 'User' is an ordinary word here, translate it.")
        }
    }

    fileprivate var isDeletion: Bool { self == .reject || self == .delete }
}

/// Why something did not happen.
struct UserFailure: Equatable {
    let action: UserAction
    let error: APIError
    /// Whether the user is in a list that was loaded afterwards.
    var isListed = false

    var title: LocalizedStringResource {
        switch action {
        case .approve: LocalizedStringResource("The user was not approved", comment: "Error title. The reason follows.")
        case .reject: LocalizedStringResource("The user was not rejected", comment: "Error title. The reason follows.")
        case .block: LocalizedStringResource("The user was not blocked", comment: "Error title. The reason follows.")
        case .unblock: LocalizedStringResource("The user was not unblocked", comment: "Error title. The reason follows.")
        case .resend: LocalizedStringResource("The invitation was not sent", comment: "Error title. The reason follows.")
        case .delete: LocalizedStringResource("The user was not deleted", comment: "Error title. The reason follows.")
        }
    }

    var reason: LocalizedStringResource {
        guard error == .notFound, isListed else { return Self.reason(error).text }
        // The built-in login answers like this for everybody. It is only offered there if the account cannot be read.
        return action == .resend
            ? LocalizedStringResource("The server found no account to invite, although the user is still in the list. NetBird’s built-in login sends no invitations.", comment: "Below 'The invitation was not sent'.")
            : LocalizedStringResource("The server did not find the user, although the user is still in the list. Try again.", comment: "Below a title such as 'The user was not blocked'.")
    }

    var quote: String? { Self.reason(error).quote }

    /// The advice for a refused form would not fit here, and neither would the one for an unreadable answer: mostly the
    /// user waits for approval by now or misses a field, and then the app sends nothing.
    static func reason(_ error: APIError) -> (text: LocalizedStringResource, quote: String?) {
        let text = ErrorText(error)
        if text.quote != nil { return (LocalizedStringResource("The server gave this reason:", comment: "Below a title such as 'The group was not deleted'. The server's own words follow."), text.quote) }
        guard error == .unexpectedResponse else { return (text.advice, nil) }
        return (LocalizedStringResource("The server answered in a way Carnelian does not expect. Someone else may have changed this user meanwhile.", comment: "Reason why a change to a user did not work."), nil)
    }
}

/// The page of one user.
@Observable final class UserDetailModel {
    let id: User.ID
    /// The open form. What it leaves to say stays on the page, however it was closed.
    var editing: UserEditModel? {
        didSet { if editing == nil, let report = oldValue?.closingReport { show(report: report) } }
    }
    /// Both speak about the list from when they came up. Every newer one, wherever it was loaded, ends them.
    var report: UserSaveReport? { notice?.version == users.version && notice?.report?.isEmpty == false ? notice?.report : nil }
    var failure: UserFailure? { notice?.version == users.version ? notice?.failure : nil }
    private var notice: (version: Int, report: UserSaveReport?, failure: UserFailure?)?
    /// Counts the notices, because the same one can come up again.
    private(set) var noticeCount = 0
    private(set) var isDeleted = false
    /// What a form or a question needs is on its way.
    private(set) var isPreparing = false
    /// Tokens and the password. One of them would take the place of the form or the question.
    var opensOtherSheets: Bool { !isPreparing && editing == nil }
    /// What is being sent without a question.
    private(set) var running: UserAction?
    /// Nil if it could not be read. `hasAskedForAccount` tells whether anybody tried.
    private(set) var account: Account?
    private(set) var hasAskedForAccount = false

    @ObservationIgnored private let users: UserStore
    @ObservationIgnored private let peerStore: PeerStore
    @ObservationIgnored private let groups: GroupStore
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges
    @ObservationIgnored private let mayReadAccount: Bool
    @ObservationIgnored private let ownAddresses: () -> Set<String>

    /// The session itself is not kept. Read-only mode can change while the page is open, and then this one is old.
    init(
        id: User.ID, users: UserStore, peers: PeerStore, groups: GroupStore, session: ServerSession,
        ownAddresses: @escaping () -> Set<String> = DeviceAddresses.tunnels
    ) {
        self.id = id
        self.users = users
        peerStore = peers
        self.groups = groups
        reads = session.reads
        changes = session.changes
        mayReadAccount = session.user.permissions.allows(.read, "accounts")
        self.ownAddresses = ownAddresses
    }

    /// Nil also when somebody else deleted them.
    var user: User? { users.list?.items.first { $0.id == id } }
    /// The peers of the user, by name. Nil if none could be read.
    var peers: [Peer]? {
        peerStore.list.map { list in
            list.items.filter { $0.userID == id }.sorted { $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id) }
        }
    }
    /// What the list of them does not say, also that it is empty.
    var peerNotes: [LocalizedStringResource] {
        guard let user else { return [] }
        return UserQuestions.doubts(
            UserPeers(of: user, list: peerStore.list, isCurrent: peerStore.problem == nil, ownAddresses: []),
            unread: LocalizedStringResource("Carnelian could not read the peers.", comment: "In place of the peers on the page of a user.")
        )
    }
    /// The names of the auto-assigned groups. Nil if the server did not send them.
    var groupNames: [String]? { user?.autoGroupIDs.map { Self.groupNames(Set($0), in: groups.list?.items ?? []) } }
    var groupsNote: LocalizedStringResource? { Self.note(onIDs: user?.autoGroupIDs, groups) }

    /// If an ID stands in for at least one of these groups. Nil also as long as the list is still on its way.
    static func note(onIDs ids: [NetBirdGroup.ID]?, _ groups: GroupStore) -> LocalizedStringResource? {
        guard let ids, !ids.isEmpty else { return nil }
        guard groups.mayBeRead else { return UserView.hiddenGroups }
        guard let list = groups.list else { return groups.problem == nil ? nil : UserView.unreadGroups }
        return ids.allSatisfy { list.has($0) == true } ? nil : UserView.unnamedGroups
    }

    /// By name. The ID stands in for a group that is not in the list.
    static func groupNames(_ ids: Set<NetBirdGroup.ID>, in groups: [NetBirdGroup]) -> [String] {
        let known = Dictionary(groups.map { ($0.id, $0.displayName) }) { first, _ in first }
        let names = ids.map { known[$0] ?? $0 }
        return names.sorted { $0.isListed(before: $1) ?? false }
    }

    // MARK: Reading

    func refresh() async {
        await users.load()
        await loadAccount()
        await peerStore.load()
        await groups.load()
    }

    private func loadAccount() async {
        var new: Account?
        if mayReadAccount {
            let answer = await reads.run { [repository = users.repository] () async throws(APIError) in try await repository.account() }
            new = try? answer?.get()
        }
        guard !reads.isOver else { return }
        (account, hasAskedForAccount) = (new, true)
    }

    private func show(report: UserSaveReport? = nil, failure: UserFailure? = nil) {
        notice = (users.version, report, failure)
        if report?.isEmpty != true { noticeCount += 1 }
    }

    // MARK: Editing

    func offersEditing(_ session: ServerSession) -> Bool { user.map { UserRights($0, me: users.me, session: session).edits } ?? false }

    /// `session` is always the current one of the page, here and below.
    func edit(_ session: ServerSession) async {
        guard !isPreparing, running == nil, editing == nil else { return }
        isPreparing = true
        defer { isPreparing = false }
        if await !users.load(), let report = notice?.report, notice?.version == users.version, !report.isReloaded {
            // With the old values, the form would take the user's own change for somebody else's.
            show(report: report)
            return
        }
        let hasGroups = await groups.load()
        await loadAccount()
        // The question before saving asks whether one of them is this device.
        await peerStore.load()
        guard !reads.isOver, let user else { return }
        let rights = UserRights(user, me: users.me, session: session)
        guard rights.edits else { return }
        editing = UserEditModel(
            // With an old list, a new group would pass for one that is not there.
            user: user, me: users.me, rights: rights, groups: hasGroups ? groups.list : nil, groupsProblem: groups.problem,
            movesPeers: account?.movesPeersWithGroups,
            peers: { [peerStore, ownAddresses] in UserPeers(of: user, list: peerStore.list, isCurrent: peerStore.problem == nil, ownAddresses: ownAddresses()) },
            repository: users.repository,
            changes: changes, isShown: { [reads] in !reads.isOver }, keep: { [users] in users.add($0) },
            reload: UserEditModel.reload(users, peerStore)
        )
    }

    func finishEditing() { editing = nil }

    /// Only the own one, and only if the built-in login has it. Not offered while that is not known.
    func offersPassword(_ session: ServerSession) -> Bool {
        guard let user, user.id == users.me?.id, user.isPending != true, !session.isReadOnly else { return false }
        return user.loginSourceID == "local" && account?.hasBuiltInLogin == true && account?.isLocalLoginDisabled != true
    }

    // MARK: Acting

    func offers(_ action: UserAction, _ session: ServerSession) -> Bool {
        guard let user else { return false }
        let rights = UserRights(user, me: users.me, session: session)
        return switch action {
        case .approve: rights.decides
        case .reject: rights.rejects
        case .block: rights.blocks && user.isBlocked == false
        case .unblock: rights.blocks && user.isBlocked == true
        case .resend: rights.invites && user.state == .invited && hasAskedForAccount && account?.hasBuiltInLogin != true
        case .delete: rights.deletes
        }
    }

    /// Looks again first. Nil if the user is in another state by now, which the page shows then, and if there is nobody
    /// to ask any more.
    func warning(for action: UserAction, _ session: ServerSession) async -> ChangeWarning? {
        guard !isPreparing, running == nil else { return nil }
        isPreparing = true
        defer { isPreparing = false }
        // About the last attempt. If the next one fails the same way, that has to be seen.
        if failure != nil { notice = nil }
        await users.load()
        let arePeersCurrent = await peerStore.load()
        guard !reads.isOver, offers(action, session), let user else { return nil }
        let perform: () async -> Void = { [self] in await send(action, for: user) }
        let peers = UserPeers(of: user, list: peerStore.list, isCurrent: arePeersCurrent, ownAddresses: ownAddresses())
        return switch action {
        case .block: UserQuestions.block(user, peers: peers, perform: perform)
        case .unblock: UserQuestions.unblock(user, perform: perform)
        case .reject: UserQuestions.reject(user, perform: perform)
        case .delete: UserQuestions.delete(user, peers: peers, perform: perform)
        // They take nothing away.
        case .approve, .resend: nil
        }
    }

    /// What VoiceOver says when a tap came to nothing because the user is not as before. The button is gone then.
    /// `isOffered` tells whether it is still there.
    func tooLate(isOffered: Bool) -> LocalizedStringResource? {
        guard !isOffered, !isDeleted, !reads.isOver else { return nil }
        if user != nil { return LocalizedStringResource("This user has changed meanwhile. The page shows the current state.", comment: "Only spoken by VoiceOver, when a button is gone after a tap on it.") }
        return users.list.map { $0.skipped == 0 ? UserView.isGone : UserView.isNotFound }
    }

    /// Approving and resending, which need no question.
    func perform(_ action: UserAction, _ session: ServerSession) async {
        guard action == .approve || action == .resend, !isPreparing, running == nil, offers(action, session), let user else { return }
        if failure != nil || report != nil { notice = nil }
        running = action
        defer { running = nil }
        await send(action, for: user)
    }

    private func send(_ action: UserAction, for user: User) async {
        await changes.run(action.isDeletion ? .userDeletion : action == .resend ? .invitation : .user, isShown: { [reads] in !reads.isOver }) { deadline in
            await send(action, for: user, with: users.repository.limited(by: deadline))
        }
    }

    /// True if it worked as wanted.
    private func send(_ action: UserAction, for user: User, with repository: UserRepository) async -> Bool {
        guard let error = await request(action, for: user, with: repository) else {
            if action.isDeletion {
                isDeleted = true
                users.forget(id)
            }
            let isReloaded = await reload()
            show(report: UserSaveReport(result: action == .resend ? .invited : .saved, isReloaded: isReloaded || isDeleted))
            return true
        }
        guard error.needsALook else {
            show(failure: UserFailure(action: action, error: error))
            return false
        }
        let isReloaded = await reload()
        let hasWorked = isReloaded ? hasWorked(action) : nil
        if hasWorked == true {
            isDeleted = action.isDeletion
            return true
        }
        // For an invitation the list never tells.
        let isUnclear = switch error {
        case .outcomeUnknown: true
        case .serverFailure: hasWorked == nil
        // Unless the user is in the new list, which `UserFailure` says.
        case .notFound: hasWorked == nil && action != .resend && !(isReloaded && self.user != nil)
        default: false
        }
        if isUnclear {
            show(report: UserSaveReport(result: action == .resend ? .maybeInvited : .unknown, isReloaded: isReloaded))
        } else {
            show(failure: UserFailure(action: action, error: error, isListed: isReloaded && self.user != nil))
        }
        return false
    }

    /// Nil if the server confirmed it.
    private func request(_ action: UserAction, for user: User, with repository: UserRepository) async -> APIError? {
        do throws(APIError) {
            switch action {
            case .approve: try await repository.approve(id: id)
            case .reject: try await repository.reject(id: id)
            case .resend: try await repository.resendInvitation(id: id)
            case .delete: try await repository.delete(id: id)
            case .block, .unblock:
                switch try await repository.save(user, edits: ["is_blocked": .bool(action == .block)], overwrite: false) {
                // Even if the list cannot be loaded now.
                case .saved(let user): users.add(user)
                case .refused(let error): return error
                case .outcomeUnknown: return .outcomeUnknown
                case .conflict: return .unexpectedResponse
                }
            }
            return nil
        } catch {
            return error
        }
    }

    /// Their peers can be gone or cut off, too.
    private func reload() async -> Bool {
        let isReloaded = await users.load()
        await peerStore.load()
        return isReloaded
    }

    /// What the list says about it. Nil if it does not tell.
    private func hasWorked(_ action: UserAction) -> Bool? {
        guard let user else {
            // They may be an entry that could not be read.
            guard users.list?.skipped == 0 else { return nil }
            return action.isDeletion
        }
        return switch action {
        // Whoever still waits may also be back already, the login still works and the ID stays the same.
        case .reject: user.isPending == false ? false : nil
        // Only somebody who was not waiting could be deleted. Whoever waits now came back with the login that still works.
        case .delete: user.isPending == true
        case .approve: user.isPending.map { !$0 }
        case .block: user.isPending == true ? false : user.isBlocked
        case .unblock: user.isPending == true ? false : user.isBlocked.map { !$0 }
        case .resend: nil
        }
    }
}

private extension APIError {
    /// The server may have done it all the same, or something about the user is not as the page shows it.
    var needsALook: Bool {
        switch self {
        case .outcomeUnknown, .serverFailure, .notFound, .rejected, .forbidden, .unexpectedResponse: true
        default: false
        }
    }
}
