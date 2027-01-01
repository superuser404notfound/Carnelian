import Foundation
import NetBirdKit

/// The setup keys of one session, and the way to change them. It also keeps the new ones that did not arrive, because the form
/// that asked for them is gone by the time they turn up.
@Observable final class SetupKeyStore: LockObserving {
    @ObservationIgnored let repository: SetupKeyRepository
    private let records: RecordStore<SetupKey>
    private let lost = LostAttempts<SetupKey>(name: \.name)
    var lostIDs: Set<SetupKey.ID> { lost.ids }
    var finding: LostFinding? { lost.finding }
    var noticeCount: Int { lost.noticeCount }

    init(session: ServerSession) {
        let repository = SetupKeyRepository(client: session.client)
        self.repository = repository
        records = RecordStore(session: session, area: .setupKeys) { () async throws(APIError) in try await repository.keys() }
        session.reads.watch(self)
    }

    func appDidLock() { lost.clear() }

    var list: ModelList<SetupKey>? { records.list }
    var problem: APIError? { records.problem }
    var version: Int { records.version }
    var isLoading: Bool { records.isLoading }

    /// Lost keys with one of `names` are not counted as news, the caller says it itself.
    @discardableResult func load(quietFor names: Set<String> = []) async -> Bool {
        let hasLoaded = await records.load()
        if hasLoaded, let list { lost.settle(list, quietFor: names) }
        return hasLoaded
    }

    /// The list right before something is sent.
    func fetch(with repository: SetupKeyRepository, quietFor names: Set<String>) async throws(APIError) -> ModelList<SetupKey> {
        let list = try await records.fetch { () async throws(APIError) in try await repository.keys() }
        lost.settle(list, quietFor: names)
        return list
    }

    /// Also in place of an older entry.
    func add(_ key: SetupKey) { records.add(key) }
    func forget(_ id: SetupKey.ID) {
        records.forget(id)
        lost.forget(id)
    }

    // MARK: New keys

    /// Nil if the server did not confirm it. `list` is from right before.
    func create(_ new: NewSetupKey, before list: ModelList<SetupKey>, with repository: SetupKeyRepository) async throws(APIError) -> (key: SetupKey, text: Secret)? {
        guard let (key, text) = try await lost.create(new.name, before: list, id: { $0.0.id }, { () async throws(APIError) in try await repository.create(new) }) else { return nil }
        records.add(key)
        return (key, text)
    }

    var isMissingSome: Bool { lost.isMissingSome }
    func mayHaveLost(_ names: Set<String>, in list: ModelList<SetupKey>?) -> Bool { lost.mayHave(names, in: list) }
    func formClosed() { lost.formClosed() }

    /// Those of `lostIDs` that are still there.
    var lostKeys: [SetupKey] { list.map { SetupKeyListModel(list: $0).visible.filter { lostIDs.contains($0.id) } } ?? [] }

    /// Somebody can have made one with the same name elsewhere, in the dashboard for example. The app cannot tell.
    func lostSentences(_ rights: SetupKeyRights) -> [LocalizedStringResource] {
        lostKeys.map { Self.mayBeLost($0.displayName) }
            + [NewSetupKeyModel.lostAdvice(rights)]
    }

    static func mayBeLost(_ name: String) -> LocalizedStringResource {
        LocalizedStringResource("The setup key “\(name.withBreakPoints)” is in the list now. It may be the new one that did not arrive. In that case nobody has seen it, and it cannot be shown any more.", comment: "Sentences below the title 'The new setup key did not arrive'. The placeholder is the name of a setup key. 'It' is this setup key.")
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
    static let unknown = LocalizedStringResource("Unknown", comment: "State or value, in place of something that the server does not tell, for example the state of a peer, a user, a policy or a setup key, or the ports of a policy. It is used for nouns of every gender, so use a form without a gender, like 'Not known'.")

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
        case (true?, _): return LocalizedStringResource("\(used), no limit", comment: "How often a setup key was used, if it can be used without end. The placeholder is a number, for example '3, no limit'. English needs no plural forms here. Add them if your language does.")
        case (false?, let limit?) where limit >= 1: return LocalizedStringResource("\(used) of \(limit)", comment: "How often a setup key was used and how often it can be used, for example '3 of 10'. English needs no plural forms here. Add them if your language does.")
        default: return LocalizedStringResource("\(used), limit unknown", comment: "How often a setup key was used, if the server does not tell how often it can be used. The placeholder is a number, for example '3, limit unknown'. English needs no plural forms here. Add them if your language does.")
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

    /// Next to a label that says "Expiry" already.
    var expiryDateText: LocalizedStringResource {
        if neverExpires == true { return LocalizedStringResource("Never", comment: "On the page of a setup key, next to 'Expiry'.") }
        return expiresAt.map { .finished($0.formatted(date: .long, time: .shortened)) } ?? Self.unknown
    }

    var lastUseText: LocalizedStringResource {
        if let lastUsed { return .finished(lastUsed.formatted(date: .abbreviated, time: .shortened)) }
        return usedTimes == 0 ? LocalizedStringResource("Never used", comment: "State of an access token or a setup key. The word stands alone, so a form without a gender is fine.") : Self.unknown
    }
}

extension SetupKeyFilter.Status {
    var title: LocalizedStringResource {
        switch self {
        case .valid: LocalizedStringResource("Valid", comment: "State of a setup key that works, and the filter that shows all setup keys in this state. The word stands alone, so a form without a gender is fine.")
        case .expired: LocalizedStringResource("Expired", comment: "State of an invite, an access token or a setup key that does not work any more, because its time is over. Also the filter that shows all setup keys in this state. The word stands alone, so a form without a gender is fine.")
        case .revoked: LocalizedStringResource("Revoked", comment: "State of a setup key that somebody switched off for good, and the filter that shows all setup keys in this state. The word stands alone, so a form without a gender is fine.")
        case .usedUp: LocalizedStringResource("Used up", comment: "State of a setup key that was used as often as it can be, and the filter that shows all setup keys in this state. The word stands alone, so a form without a gender is fine.")
        }
    }
}
