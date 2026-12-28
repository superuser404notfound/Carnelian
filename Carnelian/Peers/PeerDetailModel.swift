import Foundation
import NetBirdKit
import Observation

/// The page of one peer.
@Observable final class PeerDetailModel {
    let id: Peer.ID
    /// The open form.
    var editing: PeerEditModel?
    /// Both speak about the list from when they came up. Every newer one, wherever it was loaded, ends them.
    var report: PeerSaveReport? { notice?.version == peers.version ? notice?.report : nil }
    var deleteProblem: APIError? { notice?.version == peers.version ? notice?.deleteProblem : nil }
    private var notice: (version: Int, report: PeerSaveReport?, deleteProblem: APIError?)?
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
    @ObservationIgnored private let mayRead: Set<Area>
    @ObservationIgnored private let ownAddresses: () -> Set<String>

    init(id: Peer.ID, peers: PeerStore, session: ServerSession, ownAddresses: @escaping () -> Set<String> = DeviceAddresses.tunnels) {
        self.id = id
        self.peers = peers
        reads = session.reads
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

    /// After every change that was sent, also one with an unknown result. True if the list is a new one.
    private func loadAfterChange() async -> Bool {
        reachableAttempt += 1
        (reachable, reachableProblem, isLoadingReachable) = (nil, nil, false)
        return await peers.load()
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
        guard !isPreparing, editing == nil, let surroundings = await surroundings(), let peer else { return }
        editing = PeerEditModel(
            peer: peer, groups: surroundings.groups, repository: peers.repository, policies: surroundings.policies,
            groupsProblem: surroundings.groupsProblem, ownAddresses: ownAddresses()
        ) { [self] in await loadAfterChange() ? self.peer : nil }
    }

    func finishEditing() {
        if let report = editing?.report { notice = (peers.version, report, nil) }
        editing = nil
    }

    // MARK: Deleting

    /// Loads what the peer is part of first, so the question can name it. Nil if there is nobody to ask any more.
    func deleteWarning() async -> ChangeWarning? {
        guard !isPreparing, let surroundings = await surroundings(), let peer else { return nil }
        return PeerQuestions.delete(peer, surroundings: surroundings, ownAddresses: ownAddresses()) { [self] in await delete() }
    }

    private func delete() async {
        do throws(APIError) {
            try await peers.repository.delete(id: id)
            isDeleted = true
            peers.forget(id)
            _ = await loadAfterChange()
        } catch {
            // Either answer can mean that the peer is gone. Only the list can tell.
            guard error == .outcomeUnknown || error == .notFound else {
                notice = (peers.version, nil, error)
                return
            }
            let isReloaded = await loadAfterChange()
            if isReloaded, peer == nil {
                isDeleted = true
            } else if error == .outcomeUnknown {
                notice = (peers.version, PeerSaveReport(isReloaded: isReloaded, isUnknown: true), nil)
            } else {
                notice = (peers.version, nil, error)
            }
        }
    }
}
