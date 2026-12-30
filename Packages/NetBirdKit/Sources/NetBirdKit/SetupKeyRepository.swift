public struct NewSetupKey: Equatable, Sendable {
    public var name: String
    public var isReusable: Bool
    /// Nil never expires.
    public var days: Int?
    /// Nil is unlimited. A one-off key works once, whatever stands here.
    public var usageLimit: Int?
    public var autoGroupIDs: [String]
    public var isEphemeral, allowsExtraDNSLabels: Bool

    public init(
        name: String,
        isReusable: Bool,
        days: Int?,
        usageLimit: Int?,
        autoGroupIDs: [String],
        isEphemeral: Bool,
        allowsExtraDNSLabels: Bool
    ) {
        self.name = name
        self.isReusable = isReusable
        self.days = days
        self.usageLimit = usageLimit
        self.autoGroupIDs = autoGroupIDs
        self.isEphemeral = isEphemeral
        self.allowsExtraDNSLabels = allowsExtraDNSLabels
    }
}

public struct SetupKeyRepository: Sendable {
    /// How long a key may last. The server takes more, the app does not offer it.
    public static let days = 1...365

    private let client: APIClient

    public init(client: APIClient) {
        self.client = client
    }

    /// For one confirmed change.
    public func limited(by deadline: WriteDeadline) -> SetupKeyRepository {
        SetupKeyRepository(client: client.limited(by: deadline))
    }

    public func keys() async throws(APIError) -> ModelList<SetupKey> {
        try ModelList(raw: await client.get("/api/setup-keys"))
    }

    private func key(id: String) async throws(APIError) -> SetupKey {
        guard let key = SetupKey(raw: try await client.get(Self.path(id))), key.id == id else { throw .unexpectedResponse }
        return key
    }

    /// An error means that nothing was created.
    /// Throws `.unexpectedResponse` without writing for days outside `days`, a usage limit below 1, and when an auto
    /// group is All or cannot be found.
    public func create(_ key: NewSetupKey) async throws(APIError) -> CreateOutcome<(SetupKey, key: Secret)> {
        guard !client.isReadOnly else { throw .readOnly }
        // The server reads 0 as "never" and "unlimited", and it stores a limit of -1.
        guard key.days.map(Self.days.contains) ?? true, key.usageLimit.map({ $0 >= 1 }) ?? true
        else { throw .unexpectedResponse }
        let groups = try await client.checkedAutoGroups(key.autoGroupIDs)
        return try await client.create("/api/setup-keys", body: [
            "name": .string(key.name),
            "type": .string(key.isReusable ? "reusable" : "one-off"),
            "expires_in": .int(Int64(key.days ?? 0) * 86_400),
            "usage_limit": .int(key.isReusable ? Int64(key.usageLimit ?? 0) : 1),
            "auto_groups": groups,
            "ephemeral": .bool(key.isEphemeral),
            "allow_extra_dns_labels": .bool(key.allowsExtraDNSLabels),
        ]) { answer in
            // With a star it is the hidden form of the list, which adds no device.
            guard let created = SetupKey(raw: answer), let secret = Secret(answer["key"]), !secret.text.contains("*") else { return nil }
            return (created, key: secret)
        }
    }

    /// `original` is the key the change started from.
    /// `overwrite` skips the question about groups that somebody else changed too.
    /// An error means that nothing was changed.
    /// Throws `.unexpectedResponse` without writing for a revoked key, also one that was revoked meanwhile, for an
    /// incomplete one, and when a group is All or cannot be found.
    public func setGroups(
        _ original: SetupKey,
        to ids: Set<String>,
        overwrite: Bool
    ) async throws(APIError) -> SaveOutcome<SetupKey> {
        // Before the key, which has to be as fresh as possible.
        let groups = try await client.checkedAutoGroups(ids.sorted())
        let fresh = try await key(id: original.id)
        guard RequestShape.setupKey.isComplete(fresh.raw), fresh.isRevoked == false else { throw .unexpectedResponse }

        let changes = ObjectMerge.changes(in: ["auto_groups": groups], from: original.raw)
        switch ObjectMerge.apply(edits: changes, original: overwrite ? fresh.raw : original.raw, current: fresh.raw) {
        case .conflict(let conflicts): return .conflict(conflicts)
        case .ready(let merged):
            guard merged != fresh.raw else { return .saved(fresh) }
            return try await put(merged, id: original.id) { ObjectMerge.changes(in: changes, from: $0.raw).isEmpty }
        }
    }

    /// Final, the server takes no key back. One that is revoked already is not written again and comes back as saved.
    /// The server refuses while the key has the group All or one that is gone. Only deleting helps then.
    /// An error means that nothing was changed. Throws `.unexpectedResponse` without writing for an incomplete key.
    public func revoke(_ original: SetupKey) async throws(APIError) -> SaveOutcome<SetupKey> {
        guard !client.isReadOnly else { throw .readOnly }
        let fresh = try await key(id: original.id)
        guard RequestShape.setupKey.isComplete(fresh.raw), var fields = fresh.raw.object else { throw .unexpectedResponse }
        guard fresh.isRevoked == false else { return .saved(fresh) }
        fields["revoked"] = .bool(true)
        return try await put(.object(fields), id: original.id) { $0.isRevoked == true }
    }

    /// After `.outcomeUnknown` and `.serverFailure` the key may be gone all the same, so load again.
    public func delete(id: String) async throws(APIError) {
        _ = try await client.write(.delete, Self.path(id), body: nil)
    }

    private func put(
        _ merged: JSONValue,
        id: String,
        shows: (SetupKey) -> Bool
    ) async throws(APIError) -> SaveOutcome<SetupKey> {
        do {
            let answer = try await client.write(.put, Self.path(id), body: RequestShape.setupKey.request(from: merged))
            if let saved = SetupKey(raw: answer), saved.id == id, shows(saved) { return .saved(saved) }
        } catch {
            switch error {
            case .outcomeUnknown: break
            case .rejected: return .refused(error)
            // The server can fail after it saved.
            case .serverFailure:
                guard let current = try? await key(id: id) else { return .outcomeUnknown(current: nil) }
                return shows(current) ? .saved(current) : .refused(error)
            default: throw error
            }
        }
        return .outcomeUnknown(current: try? await key(id: id))
    }

    private static func path(_ id: String) -> String {
        "/api/setup-keys/" + APIClient.pathComponent(id)
    }
}
