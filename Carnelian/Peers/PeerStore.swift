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

    @ObservationIgnored let repository: PeerRepository
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let isAllowed: Bool
    @ObservationIgnored private var attempt = 0

    init(session: ServerSession) {
        repository = PeerRepository(client: session.client)
        reads = session.reads
        isAllowed = session.allows(.read, .peers)
    }

    /// Always asks the server again, if the user may see peers. If two loads overlap, the later one counts, and none
    /// goes on after the session.
    func load() async {
        guard isAllowed else { return }
        attempt += 1
        let mine = attempt
        isLoading = true
        let answer = await reads.run { [repository] () async throws(APIError) in try await repository.peers() }
        guard mine == attempt else { return }
        isLoading = false
        switch answer {
        case .success(let new): (list, problem) = (new, nil)
        case .failure(let error): problem = error
        case nil: break
        }
    }
}
