import Foundation
import NetBirdKit
import Observation

/// New entries that were asked for and that the server did not confirm. A store keeps them, because the form that asked is gone
/// by the time they turn up.
@Observable final class LostAttempts<Model: RawModel> where Model.ID == String {
    private struct Attempt {
        let number: Int
        let name: String
        let idsBefore: Set<Model.ID>
        let skippedBefore: Int
        /// The request is out, and no answer has come yet.
        var isOut = true
    }

    /// They stay for later lists: a slow server can still make the entry after a list without it.
    private var open: [Attempt] = []
    /// Entries on the server that are most likely the ones that did not arrive.
    private(set) var ids: Set<Model.ID> = []
    private(set) var finding: LostFinding?
    /// Counts what is new to say above the list.
    private(set) var noticeCount = 0
    /// What did arrive is not lost, whatever its name.
    @ObservationIgnored private var arrivedIDs: Set<Model.ID> = []
    @ObservationIgnored private var count = 0
    @ObservationIgnored private let name: (Model) -> String?

    init(name: @escaping (Model) -> String?) { self.name = name }

    func clear() { (open, ids, finding) = ([], [], nil) }
    func forget(_ id: Model.ID) { ids.remove(id) }

    /// Nil if the server did not confirm it. `list` is from right before.
    func create<Made, Failure: Error>(
        _ name: String, before list: ModelList<Model>, id: (Made) -> Model.ID, _ make: () async throws(Failure) -> CreateOutcome<Made>
    ) async throws(Failure) -> Made? {
        count += 1
        let number = count
        // Before it goes out: the form can go meanwhile, and a second one must not send the same again.
        open.append(Attempt(number: number, name: name, idsBefore: Set(list.items.map(\.id)), skippedBefore: list.skipped))
        let outcome: CreateOutcome<Made>
        do throws(Failure) {
            outcome = try await make()
        } catch {
            remove(number)
            throw error
        }
        guard case .created(let made) = outcome else {
            // A lock takes everything away, also what is still out.
            guard let index = open.firstIndex(where: { $0.number == number }) else { return nil }
            open[index].isOut = false
            finding = .unknown
            return nil
        }
        arrivedIDs.insert(id(made))
        remove(number)
        return made
    }

    private func remove(_ number: Int) {
        open.removeAll { $0.number == number }
        if open.isEmpty { finding = nil }
    }

    /// Lost entries with one of `names` are not counted as news, the caller says it itself.
    func settle(_ list: ModelList<Model>, quietFor names: Set<String>) {
        guard !open.isEmpty else { return }
        // A list can have a new entry before its own answer comes, and until then it would look like a lost one.
        let namesOut = Set(open.filter(\.isOut).map(\.name))
        var left: [Attempt] = []
        for (index, attempt) in open.enumerated() {
            guard !namesOut.contains(attempt.name) else {
                left.append(attempt)
                continue
            }
            // A name can come twice, so one from before does not count.
            let known = attempt.idsBefore.union(ids).union(arrivedIDs)
            let new = list.items.filter { name($0) == attempt.name && !known.contains($0.id) }.map(\.id)
            guard !new.isEmpty else {
                left.append(attempt)
                continue
            }
            // With another attempt of the same name, one is enough for this one.
            let isLastOfName = !open.dropFirst(index + 1).contains { $0.name == attempt.name }
            ids.formUnion(isLastOfName ? new[...] : new.prefix(1))
            if !names.contains(attempt.name) { noticeCount += 1 }
        }
        open = left
        if left.isEmpty { finding = nil } else if finding == .unknown, left.allSatisfy({ !namesOut.contains($0.name) && list.skipped <= $0.skippedBefore }) { finding = .notThere }
    }

    var isMissingSome: Bool { !open.isEmpty }

    /// Whether an entry that could not be read may be a lost one with one of the names, or one is still out. Without a list any may.
    func mayHave(_ names: Set<String>, in list: ModelList<Model>?) -> Bool {
        open.contains { attempt in names.contains(attempt.name) && (attempt.isOut || list.map { $0.skipped > attempt.skippedBefore } != false) }
    }

    /// The form is gone, and the list has to say it from now on.
    func formClosed() {
        if finding == nil, open.contains(where: \.isOut) { finding = .unknown }
        if finding != nil { noticeCount += 1 }
    }
}

/// What the lists said about those that have not turned up.
enum LostFinding {
    /// Only a list can settle it, and none has.
    case unknown
    case notThere

    static let latestFailed = LocalizedStringResource("The latest attempt did not work.", comment: "Notice in the form for a policy or a new setup key, after a sentence about an earlier attempt that the server did not confirm. The reason follows.")
}
