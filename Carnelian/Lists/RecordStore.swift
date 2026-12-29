import NetBirdKit
import Observation

/// One list of a session, for the menu and the screen of its area alike. It holds network data, so only views of an
/// unlocked session may keep it.
@Observable final class RecordStore<Model: RawModel> where Model.ID == String {
    /// The last list that arrived. It stays after a failed load.
    private(set) var list: ModelList<Model>?
    /// Why the latest load failed.
    private(set) var problem: APIError?
    private(set) var isLoading = false
    /// Counts the lists that arrived, to tell what is older than the latest one.
    private(set) var version = 0

    @ObservationIgnored private let read: @Sendable () async throws(APIError) -> ModelList<Model>
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let isAllowed: Bool
    @ObservationIgnored private var attempt = 0
    /// Deleted here. An answer from before may still have them.
    @ObservationIgnored private var forgotten: Set<Model.ID> = []

    /// `load` asks the server for the whole list.
    init(session: ServerSession, area: Area, load: @escaping @Sendable () async throws(APIError) -> ModelList<Model>) {
        read = load
        reads = session.reads
        isAllowed = session.allows(.read, area)
    }

    /// Always asks the server again, if the user may see the area. If two loads overlap, the later one counts, and none
    /// goes on after the session. True if this very load brought a new list.
    @discardableResult func load() async -> Bool {
        guard isAllowed else { return false }
        attempt += 1
        let mine = attempt
        isLoading = true
        let answer = await reads.run(read)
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

    /// After the server confirmed a new entry, so it shows even if the next load fails.
    func add(_ item: Model) {
        list = list?.with(item)
    }

    /// After a confirmed deletion, so the entry goes even if the next load fails.
    func forget(_ id: Model.ID) {
        forgotten.insert(id)
        list = list?.without([id])
    }
}
