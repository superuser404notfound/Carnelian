import Foundation
import NetBirdKit
import Observation

/// The groups of one session, and the way to change them.
final class GroupStore {
    let repository: GroupRepository
    private let records: RecordStore<NetBirdGroup>

    init(session: ServerSession) {
        let repository = GroupRepository(client: session.client)
        self.repository = repository
        records = RecordStore(session: session, area: .groups) { () async throws(APIError) in try await repository.groups() }
    }

    var list: ModelList<NetBirdGroup>? { records.list }
    var problem: APIError? { records.problem }
    var version: Int { records.version }
    var isLoading: Bool { records.isLoading }
    var mayBeRead: Bool { records.isAllowed }

    @discardableResult func load() async -> Bool { await records.load() }
    func add(_ group: NetBirdGroup) { records.add(group) }
    func forget(_ id: NetBirdGroup.ID) { records.forget(id) }
}

/// What this user may do with groups on this server. The rest is not shown at all.
struct GroupRights {
    let creates, changes, deletes: Bool

    init(_ session: ServerSession) {
        creates = session.allows(.create, .groups)
        changes = session.allows(.update, .groups)
        deletes = session.allows(.delete, .groups)
    }
}

extension NetBirdGroup {
    enum Origin {
        case login, integration
    }

    /// Nil for a group that somebody made, and for an origin the app does not know.
    var origin: Origin? {
        switch issued {
        case "jwt": .login
        case "integration": .integration
        default: nil
        }
    }
}

/// What the list of groups shows for a search.
struct GroupListModel {
    let list: ModelList<NetBirdGroup>
    var text = ""

    /// Two groups can have the same name, so the ID decides then.
    var visible: [NetBirdGroup] {
        let words = text.split(whereSeparator: \.isWhitespace)
        return list.items
            .filter { group in words.allSatisfy { group.displayName.localizedStandardContains($0) } }
            .sorted { $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id) }
    }
}

/// A peer as the page and the form of a group show it.
struct GroupMember: Identifiable, Equatable {
    let id: Peer.ID
    let name: String
    let address: String?
    /// False if only the group knows it. Then there is no page to open.
    let isListed: Bool

    init(_ peer: Peer) {
        (id, name, address, isListed) = (peer.id, peer.displayName, peer.ip, true)
    }

    private init(id: Peer.ID, name: String?) {
        (self.id, self.name, address, isListed) = (id, name.flatMap { $0.isEmpty ? nil : $0 } ?? id, nil, false)
    }

    /// The members the server shows, by name. One that is not among `peers` has at least the name the group gives it.
    static func all(of group: NetBirdGroup, peers: [Peer]) -> [GroupMember] {
        let known = Dictionary(peers.map { ($0.id, $0) }) { first, _ in first }
        return sorted(group.peers.map { member in
            known[member.id].map(GroupMember.init) ?? GroupMember(id: member.id, name: member.name)
        })
    }

    static func sorted(_ members: [GroupMember]) -> [GroupMember] {
        members.sorted { $0.name.isListed(before: $1.name) ?? ($0.id < $1.id) }
    }
}

/// Where a group is used, as far as the app looks and may read.
struct GroupUse {
    let usage: GroupUsage
    /// By name.
    let policies: [Policy]
    /// The areas that could not be read at all, also because the user may not.
    let unread: [Area]
    /// Single entries that could not be read.
    let unreadEntries: Int

    init(of id: NetBirdGroup.ID, policies: ModelList<Policy>?, setupKeys: ModelList<SetupKey>?, users: ModelList<User>?) {
        usage = GroupUsage.of(group: id, policies: policies?.items, setupKeys: setupKeys?.items, users: users?.items).usage
        // One at a time, because the usage has only their names.
        self.policies = (policies?.items ?? []).filter { !GroupUsage.of(group: id, policies: [$0], setupKeys: [], users: []).usage.policyNames.isEmpty }
            .sorted { $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id) }
        unread = [(Area.policies, policies == nil), (.setupKeys, setupKeys == nil), (.users, users == nil)].filter(\.1).map(\.0)
        unreadEntries = usage.unreadable + (policies?.skipped ?? 0) + (setupKeys?.skipped ?? 0) + (users?.skipped ?? 0)
    }

    var isUsed: Bool { !usage.policyNames.isEmpty || !usage.setupKeyNames.isEmpty || !usage.userNames.isEmpty }
    var isComplete: Bool { unread.isEmpty && unreadEntries == 0 }
}

/// What is around a group: the reads that its page and the way to a new one share.
struct GroupSurroundings {
    let session: ServerSession

    /// Nil if the user may not read the area, if it failed or if the session is over.
    private func read<Model>(_ area: Area, _ load: @escaping @Sendable () async throws(APIError) -> ModelList<Model>) async -> ModelList<Model>? {
        guard session.allows(.read, area), case .success(let list)? = await session.reads.run(load) else { return nil }
        return list
    }

    func policies() async -> ModelList<Policy>? {
        await read(.policies) { [repository = PeerRepository(client: session.client)] () async throws(APIError) in try await repository.policies() }
    }

    func invites() async -> ModelList<UserInvite>? {
        await read(.users) { [repository = UserRepository(client: session.client)] () async throws(APIError) in try await repository.invites() }
    }

    func use(of id: NetBirdGroup.ID) async -> GroupUse {
        async let policies = policies()
        async let setupKeys = read(.setupKeys) { [repository = GroupRepository(client: session.client)] () async throws(APIError) in try await repository.setupKeys() }
        async let users = read(.users) { [repository = UserRepository(client: session.client)] () async throws(APIError) in try await repository.users() }
        return await GroupUse(of: id, policies: policies, setupKeys: setupKeys, users: users)
    }
}

/// The way from the list to a new group.
@Observable final class NewGroupModel {
    /// The open form. What it leaves to say stays above the list, however it was closed.
    var form: GroupEditModel? {
        didSet {
            guard form == nil, let report = oldValue?.closingReport, !report.isEmpty else { return }
            notice = (groups.version, report)
            noticeCount += 1
        }
    }
    /// Every newer list ends it.
    var report: GroupSaveReport? { notice?.version == groups.version ? notice?.report : nil }
    private var notice: (version: Int, report: GroupSaveReport)?
    private(set) var noticeCount = 0
    private(set) var isPreparing = false

    @ObservationIgnored private let groups: GroupStore
    @ObservationIgnored private let peers: PeerStore
    @ObservationIgnored private let session: ServerSession

    init(groups: GroupStore, peers: PeerStore, session: ServerSession) {
        self.groups = groups
        self.peers = peers
        self.session = session
    }

    func start() async {
        guard !isPreparing, form == nil else { return }
        isPreparing = true
        defer { isPreparing = false }
        // For the names that are taken and the peers to choose from. An older list is better than no form.
        await groups.load()
        await peers.load()
        guard !session.reads.isOver else { return }
        form = GroupEditModel(
            groups: groups.list?.items ?? [], peers: peers.list, peersProblem: peers.problem, repository: groups.repository,
            changes: session.changes, isShown: { [reads = session.reads] in !reads.isOver }, keep: { [groups] in groups.add($0) },
            reload: GroupEditModel.reload(groups, peers)
        )
    }

    /// Closes the form. The new group, if there is one to open.
    func finish() -> NetBirdGroup.ID? {
        let created = form?.created?.id
        form = nil
        return created
    }
}

/// The page of one group.
@Observable final class GroupDetailModel {
    let id: NetBirdGroup.ID
    /// The open form. What it leaves to say stays on the page, however it was closed.
    var editing: GroupEditModel? {
        didSet { if editing == nil, let report = oldValue?.closingReport { show(report: report) } }
    }
    /// Both speak about the list from when they came up. Every newer one, wherever it was loaded, ends them.
    var report: GroupSaveReport? { notice?.version == groups.version ? notice?.report : nil }
    var deleteProblem: APIError? { notice?.version == groups.version ? notice?.deleteProblem : nil }
    private var notice: (version: Int, report: GroupSaveReport?, deleteProblem: APIError?)?
    /// Counts the notices, because the same one can come up again.
    private(set) var noticeCount = 0
    private(set) var isDeleted = false
    /// What a form or a question needs is on its way.
    private(set) var isPreparing = false
    /// Nil until the first look is over.
    private(set) var use: GroupUse?

    @ObservationIgnored private var useAttempt = 0
    @ObservationIgnored private let groups: GroupStore
    @ObservationIgnored private let peers: PeerStore
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges
    @ObservationIgnored private let ownAddresses: () -> Set<String>
    @ObservationIgnored private let surroundings: GroupSurroundings

    /// The session itself is only kept for reading. Read-only mode can change while the page is open, and then this one is old.
    init(id: NetBirdGroup.ID, groups: GroupStore, peers: PeerStore, session: ServerSession, ownAddresses: @escaping () -> Set<String> = DeviceAddresses.tunnels) {
        self.id = id
        self.groups = groups
        self.peers = peers
        reads = session.reads
        changes = session.changes
        surroundings = GroupSurroundings(session: session)
        self.ownAddresses = ownAddresses
    }

    /// Nil also when somebody else deleted it.
    var group: NetBirdGroup? { groups.list?.items.first { $0.id == id } }
    var members: [GroupMember] { group.map { GroupMember.all(of: $0, peers: peers.list?.items ?? []) } ?? [] }

    // MARK: Reading

    /// Also when the page opens or comes back: a change to a peer can change its groups.
    func refresh() async {
        await groups.load()
        await loadUse()
    }

    /// False if a newer look overtook this one, or if the session is over.
    @discardableResult private func loadUse() async -> Bool {
        useAttempt += 1
        let mine = useAttempt
        let new = await surroundings.use(of: id)
        guard mine == useAttempt, !reads.isOver else { return false }
        use = new
        return true
    }

    // MARK: Editing

    /// The server refuses to change All, and saving a group with something missing would throw that out.
    func offersEditing(_ rights: GroupRights) -> Bool {
        guard let group else { return false }
        return rights.changes && !group.isAll && group.isEditable
    }

    /// `rights` are the current ones of the page.
    func edit(_ rights: GroupRights) async {
        guard !isPreparing, editing == nil else { return }
        isPreparing = true
        defer { isPreparing = false }
        if await !groups.load(), let report, !report.isReloaded {
            // With the old values, the form would take the user's own change for somebody else's.
            show(report: report)
            return
        }
        await peers.load()
        let policies = await surroundings.policies()
        guard !reads.isOver, let group, offersEditing(rights) else { return }
        editing = GroupEditModel(
            group: group, groups: groups.list?.items ?? [], peers: peers.list, peersProblem: peers.problem, repository: groups.repository,
            policies: policies, ownAddresses: ownAddresses(),
            changes: changes, isShown: { [reads] in !reads.isOver }, reload: GroupEditModel.reload(groups, peers)
        )
    }

    func finishEditing() { editing = nil }

    /// What VoiceOver says when a tap came to nothing because the group is not as before. The button is gone then.
    /// `isOffered` tells whether it is still there.
    func tooLate(isOffered: Bool) -> LocalizedStringResource? {
        guard !isOffered, !isDeleted, !reads.isOver else { return nil }
        if group != nil { return LocalizedStringResource("This group has changed meanwhile. The page shows how it is now.", comment: "Only spoken by VoiceOver, when a button is gone after a tap on it.") }
        return groups.list.map { $0.skipped == 0 ? GroupView.isGone : GroupView.isNotFound }
    }

    private func show(report: GroupSaveReport? = nil, deleteProblem: APIError? = nil) {
        notice = (groups.version, report, deleteProblem)
        noticeCount += 1
    }

    // MARK: Deleting

    /// The dashboard does not delete the group of an integration either.
    func offersDeletion(_ rights: GroupRights) -> Bool {
        guard let group, let use else { return false }
        return rights.deletes && !group.isAll && group.origin != .integration && !use.isUsed
    }

    /// Looks again first. Nil if something uses the group by now, which the page shows then, and if there is nobody to
    /// ask any more.
    func deleteWarning() async -> ChangeWarning? {
        guard !isPreparing else { return nil }
        isPreparing = true
        defer { isPreparing = false }
        // About the last attempt. If the next one fails the same way, that has to be seen.
        if deleteProblem != nil { notice = nil }
        let isCurrent = await groups.load()
        let invites = await surroundings.invites()
        while await !loadUse() {
            if reads.isOver { return nil }
        }
        guard !reads.isOver, let group, let use, !use.isUsed else { return nil }
        return GroupQuestions.delete(group, isCurrent: isCurrent, invites: invites) { [self] in await delete() }
    }

    private func delete() async {
        await changes.run(.groupDeletion, isShown: { [reads] in !reads.isOver }) { deadline in
            await delete(with: groups.repository.limited(by: deadline))
            return isDeleted
        }
    }

    private func delete(with repository: GroupRepository) async {
        do throws(APIError) {
            try await repository.delete(id: id)
            isDeleted = true
            groups.forget(id)
            await groups.load()
            // They show their groups, too.
            await peers.load()
        } catch {
            switch error {
            // It may be gone all the same, and a group that was gone before is refused like one in use. Only the list can tell.
            case .outcomeUnknown, .serverFailure, .notFound, .rejected: break
            default:
                show(deleteProblem: error)
                return
            }
            let isReloaded = await groups.load()
            // It may be an entry that could not be read.
            if isReloaded, group == nil, groups.list?.skipped == 0 {
                isDeleted = true
                await peers.load()
                return
            }
            if case .rejected = error { await loadUse() }
            if error == .outcomeUnknown || !isReloaded && !error.isRefusal {
                show(report: GroupSaveReport(isReloaded: isReloaded, isUnknown: true))
            } else {
                show(deleteProblem: error)
            }
        }
    }
}

private extension APIError {
    /// The server said no, and gave a reason.
    var isRefusal: Bool { if case .rejected = self { true } else { false } }
}
