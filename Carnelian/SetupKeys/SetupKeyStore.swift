import Foundation
import NetBirdKit

/// The setup keys of one session, and the way to change them.
final class SetupKeyStore {
    let repository: SetupKeyRepository
    private let records: RecordStore<SetupKey>

    init(session: ServerSession) {
        let repository = SetupKeyRepository(client: session.client)
        self.repository = repository
        records = RecordStore(session: session, area: .setupKeys) { () async throws(APIError) in try await repository.keys() }
    }

    var list: ModelList<SetupKey>? { records.list }
    var problem: APIError? { records.problem }
    var version: Int { records.version }
    var completeVersion: Int { records.completeVersion }
    var isLoading: Bool { records.isLoading }

    @discardableResult func load() async -> Bool { await records.load() }
    /// Also in place of an older entry.
    func add(_ key: SetupKey) { records.add(key) }
    func forget(_ id: SetupKey.ID) { records.forget(id) }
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
    static let unknown = LocalizedStringResource("Unknown", comment: "In place of something that the server does not tell, for example the state of a peer, a user or a setup key.")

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
