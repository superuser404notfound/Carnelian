import Foundation
import NetBirdKit
import Observation

/// The page of one peer.
@Observable final class PeerDetailModel {
    let id: Peer.ID
    /// The open form. What it leaves to say stays on the page, however it was closed.
    var editing: PeerEditModel? {
        didSet { if editing == nil, let report = oldValue?.closingReport { show(report: report) } }
    }
    /// Both speak about the list from when they came up. Every newer one, wherever it was loaded, ends them.
    var report: PeerSaveReport? { notice?.version == peers.version ? notice?.report : nil }
    var deleteProblem: APIError? { notice?.version == peers.version ? notice?.deleteProblem : nil }
    private var notice: (version: Int, report: PeerSaveReport?, deleteProblem: APIError?)?
    /// Counts the notices, because the same one can come up again.
    private(set) var noticeCount = 0
    private(set) var isDeleted = false
    /// The groups and policies for a form or a question are on their way.
    private(set) var isPreparing = false

    /// Loaded only when somebody wants to see them.
    private(set) var reachable: ModelList<Peer>?
    private(set) var reachableProblem: APIError?
    private(set) var isLoadingReachable = false

    private(set) var userName: String?

    @ObservationIgnored private var reachableAttempt = 0

    @ObservationIgnored private let peers: PeerStore
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges
    @ObservationIgnored private let mayRead: Set<Area>
    @ObservationIgnored private let ownAddresses: () -> Set<String>

    init(id: Peer.ID, peers: PeerStore, session: ServerSession, ownAddresses: @escaping () -> Set<String> = DeviceAddresses.tunnels) {
        self.id = id
        self.peers = peers
        reads = session.reads
        changes = session.changes
        mayRead = Set(Area.allCases.filter { session.allows(.read, $0) })
        self.ownAddresses = ownAddresses
    }

    /// Nil also when somebody else deleted it.
    var peer: Peer? { peers.list?.items.first { $0.id == id } }

    // MARK: Reading

    func refresh() async {
        await peers.load()
        if reachable != nil || reachableProblem != nil { await loadReachable() }
    }

    /// What stands below "Can reach", from top to bottom.
    enum ReachableRow: Equatable {
        case ask, loading, problem(APIError), peers
    }

    var reachableRows: [ReachableRow] {
        if isLoadingReachable { return [reachable == nil ? .loading : .peers] }
        let rows = [reachableProblem.map(ReachableRow.problem), reachable.map { _ in .peers }].compactMap(\.self)
        return rows.isEmpty ? [.ask] : rows
    }

    func loadReachable() async {
        guard !isLoadingReachable else { return }
        reachableAttempt += 1
        let mine = reachableAttempt
        isLoadingReachable = true
        let answer = await reads.run { [repository = peers.repository, id] () async throws(APIError) in try await repository.accessiblePeers(id: id) }
        // Something changed meanwhile, so this is out of date.
        guard mine == reachableAttempt else { return }
        isLoadingReachable = false
        switch answer {
        case .success(let list): (reachable, reachableProblem) = (list, nil)
        case .failure(let error): reachableProblem = error
        case nil: break
        }
    }

    /// After every change that was sent, also one with an unknown result.
    private func forgetReachable() {
        reachableAttempt += 1
        (reachable, reachableProblem, isLoadingReachable) = (nil, nil, false)
    }

    /// The peer itself only has the ID of its user.
    func loadUserName() async {
        guard userName == nil, mayRead.contains(.users), let userID = peer?.userID, !userID.isEmpty else { return }
        if case .success(let names) = await reads.run({ [repository = peers.repository] () async throws(APIError) in try await repository.userNames() }) {
            userName = names[userID]
        }
    }

    /// Nil once the session is over. Nobody may be asked anything then.
    private func surroundings() async -> PeerSurroundings? {
        isPreparing = true
        defer { isPreparing = false }
        var result = PeerSurroundings()
        let repository = peers.repository
        if mayRead.contains(.groups) {
            guard let answer = await reads.run({ () async throws(APIError) in try await repository.groups() }) else { return nil }
            switch answer {
            case .success(let groups): result.groups = groups
            case .failure(let error): result.groupsProblem = error
            }
        }
        if mayRead.contains(.policies) {
            guard let answer = await reads.run({ () async throws(APIError) in try await repository.policies() }) else { return nil }
            result.policies = try? answer.get()
        }
        return result
    }

    // MARK: Editing

    func edit() async {
        guard !isPreparing, editing == nil else { return }
        if let report, !report.isReloaded {
            // With the old values, the form would take the user's own change for somebody else's.
            isPreparing = true
            defer { isPreparing = false }
            guard await peers.load() else {
                // The notice says already that the values may be old.
                if peers.version == notice?.version { show(report: report) }
                return
            }
        }
        guard let surroundings = await surroundings(), let peer else { return }
        editing = PeerEditModel(
            peer: peer, groups: surroundings.groups, repository: peers.repository, policies: surroundings.policies,
            groupsProblem: surroundings.groupsProblem, ownAddresses: ownAddresses(),
            changes: changes, isShown: { [reads] in !reads.isOver }
        ) { [weak self, peers, id] in
            // Not `self`: this page holds the form, and both hold the data of a session that may be over.
            self?.forgetReachable()
            return await peers.load() ? peers.list?.items.first { $0.id == id } : nil
        }
    }

    func finishEditing() { editing = nil }

    private func show(report: PeerSaveReport? = nil, deleteProblem: APIError? = nil) {
        notice = (peers.version, report, deleteProblem)
        noticeCount += 1
    }

    // MARK: Deleting

    /// Loads what the peer is part of first, so the question can name it. Nil if there is nobody to ask any more.
    func deleteWarning() async -> ChangeWarning? {
        guard !isPreparing else { return nil }
        // About the last attempt. If the next one fails the same way, that has to be seen.
        if deleteProblem != nil { notice = nil }
        guard let surroundings = await surroundings(), let peer else { return nil }
        return PeerQuestions.delete(peer, surroundings: surroundings, ownAddresses: ownAddresses()) { [self] in await delete() }
    }

    private func delete() async {
        await changes.run(.peerDeletion, isShown: { [reads] in !reads.isOver }) { deadline in
            await delete(with: peers.repository.limited(by: deadline))
            return isDeleted
        }
    }

    private func delete(with repository: PeerRepository) async {
        do throws(APIError) {
            try await repository.delete(id: id)
            isDeleted = true
            peers.forget(id)
            forgetReachable()
            await peers.load()
        } catch {
            // Either answer can mean that the peer is gone. Only the list can tell.
            guard error == .outcomeUnknown || error == .notFound else {
                show(deleteProblem: error)
                return
            }
            forgetReachable()
            let isReloaded = await peers.load()
            if isReloaded, peer == nil {
                isDeleted = true
            } else if error == .outcomeUnknown {
                show(report: PeerSaveReport(isReloaded: isReloaded, isUnknown: true))
            } else {
                show(deleteProblem: error)
            }
        }
    }
}
