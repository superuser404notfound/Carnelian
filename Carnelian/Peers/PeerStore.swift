import NetBirdKit
import Observation

/// The peers of one session, for the menu and the Peers screen alike. It holds network data, so only views of an
/// unlocked session may keep it.
@Observable final class PeerStore {
    /// The last list that arrived. It stays after a failed load.
    private(set) var list: ModelList<Peer>?
    /// Why the latest load failed.
    private(set) var problem: APIError?
    private(set) var isLoading = false
    /// Counts the lists that arrived, to tell what is older than the latest one.
    private(set) var version = 0

    @ObservationIgnored let repository: PeerRepository
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let isAllowed: Bool
    @ObservationIgnored private var attempt = 0
    /// Deleted here. An answer from before may still have them.
    @ObservationIgnored private var forgotten: Set<Peer.ID> = []

    init(session: ServerSession) {
        repository = PeerRepository(client: session.client)
        reads = session.reads
        isAllowed = session.allows(.read, .peers)
    }

    /// Always asks the server again, if the user may see peers. If two loads overlap, the later one counts, and none
    /// goes on after the session. True if this very load brought a new list.
    @discardableResult func load() async -> Bool {
        guard isAllowed else { return false }
        attempt += 1
        let mine = attempt
        isLoading = true
        let answer = await reads.run { [repository] () async throws(APIError) in try await repository.peers() }
        guard mine == attempt else { return false }
        isLoading = false
        switch answer {
        case .success(let new):
            (list, problem) = (new.without(forgotten), nil)
            version += 1
            return true
        case .failure(let error): problem = error
        case nil: break
        }
        return false
    }

    /// After a confirmed deletion, so the peer goes even if the next load fails.
    func forget(_ id: Peer.ID) {
        forgotten.insert(id)
        list = list?.without([id])
    }
}
