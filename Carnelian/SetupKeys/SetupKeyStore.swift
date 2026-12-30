import Foundation
import NetBirdKit

/// The setup keys of one session, and the way to change them. It also keeps the new ones that did not arrive, because the form
/// that asked for them is gone by the time they turn up.
@Observable final class SetupKeyStore: LockObserving {
    /// A key that was asked for, and the server did not confirm it.
    private struct Lost {
        let name: String
        let idsBefore: Set<SetupKey.ID>
        let skippedBefore: Int
    }

    /// What the lists said about those that have not turned up.
    enum Finding {
        /// Only a list can settle it, and none has.
        case unknown
        case notThere
    }

    @ObservationIgnored let repository: SetupKeyRepository
    private let records: RecordStore<SetupKey>
    /// They stay for later lists: a slow server can still make the key after a list without it.
    private var lost: [Lost] = []
    /// Keys on the server that are most likely the ones that did not arrive.
    private(set) var lostIDs: Set<SetupKey.ID> = []
    private(set) var finding: Finding?
    /// Counts what is new to say above the list.
    private(set) var noticeCount = 0
    /// What did arrive is not lost, whatever its name.
    @ObservationIgnored private var arrivedIDs: Set<SetupKey.ID> = []
    /// A list can have a new key before its own answer comes, and until then it would look like a lost one.
    @ObservationIgnored private var isCreating = false

    init(session: ServerSession) {
        let repository = SetupKeyRepository(client: session.client)
        self.repository = repository
        records = RecordStore(session: session, area: .setupKeys) { () async throws(APIError) in try await repository.keys() }
        session.reads.watch(self)
    }

    func appDidLock() { (lost, lostIDs, finding) = ([], [], nil) }

    var list: ModelList<SetupKey>? { records.list }
    var problem: APIError? { records.problem }
    var version: Int { records.version }
    var isLoading: Bool { records.isLoading }

    /// Lost keys with one of `names` are not counted as news, the caller says it itself.
    @discardableResult func load(quietFor names: Set<String> = []) async -> Bool {
        let hasLoaded = await records.load()
        if hasLoaded, let list { settle(list, quietFor: names) }
        return hasLoaded
    }

    /// Also in place of an older entry.
    func add(_ key: SetupKey) { records.add(key) }
    func forget(_ id: SetupKey.ID) {
        records.forget(id)
        lostIDs.remove(id)
    }

    // MARK: New keys

    /// Nil if the server did not confirm it. `list` is from right before.
    func create(_ new: NewSetupKey, before list: ModelList<SetupKey>, with repository: SetupKeyRepository) async throws(APIError) -> (key: SetupKey, text: Secret)? {
        isCreating = true
        defer { isCreating = false }
        guard case .created(let (key, text)) = try await repository.create(new) else {
            lost.append(Lost(name: new.name, idsBefore: Set(list.items.map(\.id)), skippedBefore: list.skipped))
            finding = .unknown
            return nil
        }
        arrivedIDs.insert(key.id)
        records.add(key)
        return (key, text)
    }

    func settle(_ list: ModelList<SetupKey>, quietFor names: Set<String>) {
        guard !isCreating, !lost.isEmpty else { return }
        var open: [Lost] = []
        for (index, attempt) in lost.enumerated() {
            // A name can come twice, so one from before does not count.
            let known = attempt.idsBefore.union(lostIDs).union(arrivedIDs)
            let new = list.items.filter { $0.name == attempt.name && !known.contains($0.id) }.map(\.id)
            guard !new.isEmpty else {
                open.append(attempt)
                continue
            }
            // With another attempt of the same name, one is enough for this one.
            let isLastOfName = !lost.dropFirst(index + 1).contains { $0.name == attempt.name }
            lostIDs.formUnion(isLastOfName ? new[...] : new.prefix(1))
            if !names.contains(attempt.name) { noticeCount += 1 }
        }
        lost = open
        if open.isEmpty { finding = nil } else if finding == .unknown, open.allSatisfy({ list.skipped <= $0.skippedBefore }) { finding = .notThere }
    }

    var isMissingSome: Bool { !lost.isEmpty }

    /// Whether an entry that could not be read may be a lost key with one of the names. Without a list any may.
    func mayHaveLost(_ names: Set<String>, in list: ModelList<SetupKey>?) -> Bool {
        lost.contains { attempt in names.contains(attempt.name) && list.map { $0.skipped > attempt.skippedBefore } != false }
    }

    /// The form is gone, and the list has to say it from now on.
    func formClosed() { if finding != nil { noticeCount += 1 } }

    /// Those of `lostIDs` that are still there.
    var lostKeys: [SetupKey] { list.map { SetupKeyListModel(list: $0).visible.filter { lostIDs.contains($0.id) } } ?? [] }

    /// Somebody can have made one with the same name elsewhere, in the dashboard for example. The app cannot tell.
    func lostSentences(_ rights: SetupKeyRights) -> [LocalizedStringResource] {
        lostKeys.map { LocalizedStringResource("“\($0.displayName.withBreakPoints)” is in the list now. It may be the one that did not arrive. In that case nobody has seen it, and it cannot be shown any more.", comment: "Below 'The new token did not arrive' or 'The new setup key did not arrive'. The placeholder is the name of an access token or a setup key.") }
            + [NewSetupKeyModel.lostAdvice(rights)]
    }
}

/// What this user may do with setup keys on this server. The rest is not shown at all.
struct SetupKeyRights {
    let creates, changes, deletes: Bool

    init(_ session: ServerSession) {
        creates = session.allows(.create, .setupKeys)
        changes = session.allows(.update, .setupKeys)
        deletes = session.allows(.delete, .setupKeys)
    }
}

struct SetupKeyFilter: Equatable {
    nonisolated enum Status: CaseIterable {
        case valid, expired, revoked, usedUp
    }

    var status: Status?
    var text = ""

    /// Every word has to be somewhere in the name.
    func matches(_ key: SetupKey) -> Bool {
        if let status, key.status() != status { return false }
        return text.split(whereSeparator: \.isWhitespace).allSatisfy { key.displayName.localizedStandardContains($0) }
    }
}

/// What the list of setup keys shows for a filter.
struct SetupKeyListModel {
    let list: ModelList<SetupKey>
    var filter = SetupKeyFilter()

    /// Two keys can have the same name, so the ID decides then.
    var visible: [SetupKey] {
        list.items.filter(filter.matches).sorted { $0.displayName.isListed(before: $1.displayName) ?? ($0.id < $1.id) }
    }

    func count(_ status: SetupKeyFilter.Status?) -> Int { status.map { status in list.items.count { $0.status() == status } } ?? list.items.count }
}

extension SetupKey {
    var displayName: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? id }

    /// A revoked key stays revoked, the server calls it expired all the same once its time is over. Nil for a state the app
    /// does not know. The server says how it was when the list was loaded, and the time can be over since.
    func status(now: Date = .now) -> SetupKeyFilter.Status? {
        if isRevoked == true { return .revoked }
        return switch state {
        case "valid": expiresAt.map { $0 <= now } == true ? .expired : .valid
        case "expired": .expired
        case "revoked": .revoked
        case "overused": .usedUp
        default: nil
        }
    }
}

/// In the words of the pages.
@MainActor extension SetupKey {
    static let unknown = LocalizedStringResource("Unknown", comment: "In place of something that the server does not tell, for example the state of a peer, a user, a policy or a setup key.")

    var typeText: LocalizedStringResource {
        switch isReusable {
        case false?: LocalizedStringResource("One-off", comment: "Type of a setup key that works once, as in the NetBird dashboard. Do not translate.")
        case true?: LocalizedStringResource("Reusable", comment: "Type of a setup key that works more than once, as in the NetBird dashboard. Do not translate.")
        case nil: type.flatMap { $0.isEmpty ? nil : .finished($0.withBreakPoints) } ?? Self.unknown
        }
    }

    var usesText: LocalizedStringResource {
        guard let used = usedTimes else { return Self.unknown }
        switch (isUnlimited, usageLimit) {
        case (true?, _): return LocalizedStringResource("\(used), no limit", comment: "How often a setup key was used, if it can be used without end. The placeholder is a number.")
        case (false?, let limit?) where limit >= 1: return LocalizedStringResource("\(used) of \(limit)", comment: "How often a setup key was used and how often it can be used, for example 3 of 10.")
        default: return LocalizedStringResource("\(used), limit unknown", comment: "How often a setup key was used, if the server does not tell how often it can be used. The placeholder is a number.")
        }
    }

    func expiryText(now: Date = .now) -> LocalizedStringResource {
        if neverExpires == true { return LocalizedStringResource("Never expires", comment: "On a setup key, and the switch in the form for a new one.") }
        guard let expiresAt else { return LocalizedStringResource("Expiry unknown", comment: "On a setup key, if the server does not tell until when it works.") }
        let text = expiresAt.formatted(date: .long, time: .shortened)
        return expiresAt <= now
            ? LocalizedStringResource("Expired on \(text)", comment: "On an invite, an access token or a setup key. The placeholder is a date with the time.")
            : LocalizedStringResource("Expires on \(text)", comment: "On an invite, an access token or a setup key. The placeholder is a date.")
    }

    var lastUseText: LocalizedStringResource {
        if let lastUsed { return .finished(lastUsed.formatted(date: .abbreviated, time: .shortened)) }
        return usedTimes == 0 ? LocalizedStringResource("Never used", comment: "On an access token or a setup key.") : Self.unknown
    }
}

extension SetupKeyFilter.Status {
    var title: LocalizedStringResource {
        switch self {
        case .valid: LocalizedStringResource("Valid", comment: "State of a setup key that works, and the filter for it.")
        case .expired: LocalizedStringResource("Expired", comment: "State of an invite, an access token or a setup key that does not work any more.")
        case .revoked: LocalizedStringResource("Revoked", comment: "State of a setup key that somebody switched off for good, and the filter for it.")
        case .usedUp: LocalizedStringResource("Used up", comment: "State of a setup key that was used as often as it can be, and the filter for it.")
        }
    }
}
