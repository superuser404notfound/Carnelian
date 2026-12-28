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
    @ObservationIgnored private var attempt = 0

    init(repository: PeerRepository) { self.repository = repository }

    /// Always asks the server again. If two loads overlap, the later one counts.
    func load() async {
        attempt += 1
        let mine = attempt
        isLoading = true
        // In a task of its own: SwiftUI cancels a pull when the view is drawn anew, which would look like a lost
        // connection.
        let answer = await Task { [repository] () -> Result<ModelList<Peer>, APIError> in
            do throws(APIError) {
                return .success(try await repository.peers())
            } catch {
                return .failure(error)
            }
        }.value
        guard mine == attempt else { return }
        isLoading = false
        switch answer {
        case .success(let new): (list, problem) = (new, nil)
        case .failure(let error): problem = error
        }
    }
}
