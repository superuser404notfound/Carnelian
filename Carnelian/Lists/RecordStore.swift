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
    /// Without the right nothing is loaded, and nothing fails.
    @ObservationIgnored let isAllowed: Bool
    /// Counts everything that asks for the list, to tell which answer is the later one.
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var latestLoad = 0
    /// The attempt that `list` came from.
    @ObservationIgnored private var listAttempt = 0
    /// Whether a list came that was asked for with the latest load or after it.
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
    /// goes on after the session. True if there is a list now that was asked for with the latest load or after it, also if a form
    /// fetched it and the load itself failed. Never for a list from before the latest load: a form can have sent something in
    /// between, and such a list does not know what came of it.
    @discardableResult func load() async -> Bool {
        guard isAllowed else { return false }
        attempt += 1
        let mine = attempt
        latestLoad = mine
        isLoading = true
        let answer = await reads.run(read)
        guard mine == latestLoad else {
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
            take(new, from: mine)
            problem = nil
            hasLoaded = true
        // The list is newer than this failure, so there is nothing wrong with it.
        case .failure where listAttempt > mine: hasLoaded = true
        case .failure(let error): problem = error
        case nil: break
        }
        return hasLoaded
    }

    /// For a form that needs the list right before it sends, with its own deadline. What the form learns from it has to be in the
    /// list on screen too. After the session the form gets it, but nobody else does.
    func fetch(_ read: () async throws(APIError) -> ModelList<Model>) async throws(APIError) -> ModelList<Model> {
        attempt += 1
        let mine = attempt
        let new = try await read()
        guard isAllowed, !reads.isOver else { return new }
        take(new, from: mine)
        if latestLoad < mine { problem = nil }
        return list ?? new
    }

    /// An answer that was asked for before the one that is here says nothing new.
    private func take(_ new: ModelList<Model>, from mine: Int) {
        guard mine > listAttempt else { return }
        list = new.without(Set(forgotten.filter { $0.value >= mine }.keys))
        listAttempt = mine
        version += 1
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
