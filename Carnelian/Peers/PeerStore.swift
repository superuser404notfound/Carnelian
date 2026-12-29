import NetBirdKit

/// The peers of one session, and the way to change them.
final class PeerStore {
    let repository: PeerRepository
    private let records: RecordStore<Peer>

    init(session: ServerSession) {
        let repository = PeerRepository(client: session.client)
        self.repository = repository
        records = RecordStore(session: session, area: .peers) { () async throws(APIError) in try await repository.peers() }
    }

    var list: ModelList<Peer>? { records.list }
    var problem: APIError? { records.problem }
    var isLoading: Bool { records.isLoading }
    var version: Int { records.version }

    @discardableResult func load() async -> Bool { await records.load() }
    func forget(_ id: Peer.ID) { records.forget(id) }
}
