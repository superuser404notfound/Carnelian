import Foundation
import NetBirdKit
import Observation

/// The page of one peer.
@Observable final class PeerDetailModel {
    let id: Peer.ID
    /// The open form.
    var editing: PeerEditModel?
    private(set) var report: PeerSaveReport?
    private(set) var deleteProblem: APIError?
    private(set) var isDeleted = false
    /// The groups and policies for a form or a question are on their way.
    private(set) var isPreparing = false

    /// Loaded only when somebody wants to see them.
    private(set) var reachable: ModelList<Peer>?
    private(set) var reachableProblem: APIError?
    private(set) var isLoadingReachable = false

    private(set) var userName: String?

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
        if await peers.load() { report = nil }
        if reachable != nil { await loadReachable() }
    }

    func loadReachable() async {
        guard !isLoadingReachable else { return }
        isLoadingReachable = true
        defer { isLoadingReachable = false }
        switch await reads.run({ [repository = peers.repository, id] () async throws(APIError) in try await repository.accessiblePeers(id: id) }) {
        case .success(let list): (reachable, reachableProblem) = (list, nil)
        case .failure(let error): reachableProblem = error
        case nil: break
        }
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
            result.groups = try? answer.get()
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
        (report, deleteProblem) = (nil, nil)
        editing = PeerEditModel(
            peer: peer, groups: surroundings.groups, repository: peers.repository, policies: surroundings.policies, ownAddresses: ownAddresses()
        ) { [peers, id] in
            await peers.load() ? peers.list?.items.first { $0.id == id } : nil
        }
    }

    func finishEditing() {
        report = editing?.report
        editing = nil
    }

    // MARK: Deleting

    /// Loads what the peer is part of first, so the question can name it. Nil if there is nobody to ask any more.
    func deleteWarning() async -> ChangeWarning? {
        guard !isPreparing, let surroundings = await surroundings(), let peer else { return nil }
        (report, deleteProblem) = (nil, nil)
        return PeerQuestions.delete(peer, surroundings: surroundings, ownAddresses: ownAddresses()) { [self] in await delete() }
    }

    private func delete() async {
        do throws(APIError) {
            try await peers.repository.delete(id: id)
            isDeleted = true
            peers.forget(id)
            await peers.load()
        } catch {
            // Either answer can mean that the peer is gone. Only the list can tell.
            guard error == .outcomeUnknown || error == .notFound else {
                deleteProblem = error
                return
            }
            let isReloaded = await peers.load()
            if isReloaded, peer == nil {
                isDeleted = true
            } else if error == .outcomeUnknown {
                report = PeerSaveReport(isReloaded: isReloaded, isUnknown: true)
            } else {
                deleteProblem = error
            }
        }
    }
}
