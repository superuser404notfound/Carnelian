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
    /// The same without the lists with entries that could not be read. Those do not prove that something is missing.
    private(set) var completeVersion = 0

    @ObservationIgnored private let read: @Sendable () async throws(APIError) -> ModelList<Model>
    @ObservationIgnored private let reads: SessionReads
    /// Without the right nothing is loaded, and nothing fails.
    @ObservationIgnored let isAllowed: Bool
    @ObservationIgnored private var attempt = 0
    /// Whether the latest load brought a list.
    @ObservationIgnored private var hasLoaded = false
    /// Loads that a later one overtook. They wait for its result.
    @ObservationIgnored private var overtaken: [CheckedContinuation<Bool, Never>] = []
    /// Deleted here, with the latest attempt at that time. Its answer may still have them. A later one is right even if it
    /// has them again: a deleted user who signs in once more gets the same ID.
    @ObservationIgnored private var forgotten: [Model.ID: Int] = [:]

    /// `load` asks the server for the whole list.
    init(isAllowed: Bool, reads: SessionReads, load: @escaping @Sendable () async throws(APIError) -> ModelList<Model>) {
        read = load
        self.reads = reads
        self.isAllowed = isAllowed
    }

    convenience init(session: ServerSession, area: Area, load: @escaping @Sendable () async throws(APIError) -> ModelList<Model>) {
        self.init(isAllowed: session.allows(.read, area), reads: session.reads, load: load)
    }

    /// Always asks the server again, if the user may see the area. If two loads overlap, the later one counts, and none
    /// goes on after the session. True if the server answered with a list since the call.
    @discardableResult func load() async -> Bool {
        guard isAllowed else { return false }
        attempt += 1
        let mine = attempt
        isLoading = true
        let answer = await reads.run(read)
        guard mine == attempt else {
            guard isLoading else { return hasLoaded }
            return await withCheckedContinuation { overtaken.append($0) }
        }
        isLoading = false
        hasLoaded = false
        defer {
            overtaken.forEach { $0.resume(returning: hasLoaded) }
            overtaken = []
        }
        switch answer {
        case .success(let new):
            (list, problem) = (new.without(Set(forgotten.filter { $0.value >= mine }.keys)), nil)
            version += 1
            if new.skipped == 0 { completeVersion += 1 }
            hasLoaded = true
        case .failure(let error): problem = error
        case nil: break
        }
        return hasLoaded
    }

    /// After the server confirmed a new entry, so it shows even if the next load fails.
    func add(_ item: Model) {
        list = list?.with(item)
    }

    /// After a confirmed deletion, so the entry goes even if the next load fails.
    func forget(_ id: Model.ID) {
        forgotten[id] = attempt
        list = list?.without([id])
    }
}
