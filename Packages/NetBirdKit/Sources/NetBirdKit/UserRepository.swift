import Foundation

public struct UserRepository: Sendable {
    /// How long an invite link may last.
    public static let inviteDays = 1...30
    /// How long an access token may last, the limits of the server.
    public static let tokenDays = 1...365

    private let client: APIClient

    public init(client: APIClient) {
        self.client = client
    }

    /// For one confirmed change.
    public func limited(by deadline: WriteDeadline) -> UserRepository {
        UserRepository(client: client.limited(by: deadline))
    }

    // MARK: - Users

    public func users() async throws(APIError) -> ModelList<User> {
        try ModelList(raw: await client.get("/api/users"))
    }

    public func account() async throws(APIError) -> Account {
        guard let account = try ModelList<Account>(raw: await client.get("/api/accounts")).items.first
        else { throw .unexpectedResponse }
        return account
    }

    /// The server has no request for a single one.
    private func user(id: String) async throws(APIError) -> User {
        guard let user = try await users().items.first(where: { $0.id == id }) else { throw .notFound }
        return user
    }

    /// `original` is the user the change started from. The edits go on top of what the server has now.
    /// `overwrite` skips the question about fields that somebody else changed too, everything else of theirs stays.
    /// An error means that nothing was changed.
    /// Throws `.unexpectedResponse` without writing when an edit is not for `role`, `auto_groups` or `is_blocked`,
    /// when the user is incomplete, and for a user who waits for approval.
    public func save(
        _ original: User,
        edits: [String: JSONValue],
        overwrite: Bool
    ) async throws(APIError) -> SaveOutcome<User> {
        guard !client.isReadOnly else { throw .readOnly }
        guard RequestShape.user.accepts(edits) else { throw .unexpectedResponse }

        let fresh = try await user(id: original.id)
        // The server would unblock a pending user and leave them pending.
        guard fresh.isPending != true, RequestShape.user.isComplete(fresh.raw) else { throw .unexpectedResponse }

        let changes = ObjectMerge.changes(in: edits, from: original.raw)
        let merged: JSONValue
        switch ObjectMerge.apply(edits: changes, original: overwrite ? fresh.raw : original.raw, current: fresh.raw) {
        case .conflict(let conflicts): return .conflict(conflicts)
        case .ready(let value): merged = value
        }
        guard merged != fresh.raw else { return .saved(fresh) }

        func shows(_ user: User) -> Bool { ObjectMerge.changes(in: changes, from: user.raw).isEmpty }
        do {
            let answer = try await client.write(.put, Self.path(original.id), body: RequestShape.user.request(from: merged))
            if let saved = User(raw: answer), saved.id == original.id, shows(saved) { return .saved(saved) }
        } catch {
            switch error {
            case .outcomeUnknown: break
            case .rejected: return .refused(error)
            // The server builds its answer after saving, so it can fail with the change already made.
            case .serverFailure:
                guard let current = try? await user(id: original.id) else { return .outcomeUnknown(current: nil) }
                return shows(current) ? .saved(current) : .refused(error)
            default: throw error
            }
        }
        return .outcomeUnknown(current: try? await user(id: original.id))
    }

    /// Deletes the user's peers too.
    /// After `.outcomeUnknown` and `.serverFailure` the user may be gone all the same, so load again.
    public func delete(id: String) async throws(APIError) {
        _ = try await client.write(.delete, Self.path(id), body: nil)
    }

    /// After `.outcomeUnknown` and `.serverFailure` the user may be approved all the same, so load again.
    public func approve(id: String) async throws(APIError) {
        _ = try await client.write(.post, Self.path(id) + "/approve", body: nil)
    }

    /// Deletes the user who waits for approval.
    /// After `.outcomeUnknown` and `.serverFailure` the user may be gone all the same, so load again.
    public func reject(id: String) async throws(APIError) {
        _ = try await client.write(.delete, Self.path(id) + "/reject", body: nil)
    }

    /// Asks the login service to send its mail again. After `.outcomeUnknown` and `.serverFailure` it may have done so.
    /// The built-in login sends no mail and answers `.notFound`, although the user exists.
    public func resendInvitation(id: String) async throws(APIError) {
        _ = try await client.write(.post, Self.path(id) + "/invite", body: nil)
    }

    // MARK: - New users

    // For everything created below, an error means that nothing was created.

    public func createServiceUser(name: String, role: String) async throws(APIError) -> CreateOutcome<User> {
        try await client.create("/api/users", body: [
            "name": .string(name),
            "role": .string(role),
            "auto_groups": .array([]),
            "is_service_user": .bool(true),
        ], read: User.init)
    }

    /// The server makes up the password. Nil when it shows none, as with another login service than the built-in one.
    /// Throws `.unexpectedResponse` without writing when an auto group is All or cannot be found.
    public func createUser(
        name: String,
        email: String,
        role: String,
        autoGroupIDs: [String]
    ) async throws(APIError) -> CreateOutcome<(User, password: Secret?)> {
        let groups = try await checkedAutoGroups(autoGroupIDs)
        return try await client.create("/api/users", body: [
            "name": .string(name),
            "email": .string(email),
            "role": .string(role),
            "auto_groups": groups,
            "is_service_user": .bool(false),
        ]) { answer in
            User(raw: answer).map { ($0, password: Secret(answer["password"])) }
        }
    }

    // MARK: - Invites

    public func invites() async throws(APIError) -> ModelList<UserInvite> {
        try ModelList(raw: await client.get("/api/users/invites"))
    }

    /// Throws `.unexpectedResponse` without writing for days outside `inviteDays` and when an auto group is All or
    /// cannot be found.
    public func createInvite(
        name: String,
        email: String,
        role: String,
        autoGroupIDs: [String],
        days: Int
    ) async throws(APIError) -> CreateOutcome<(UserInvite, token: Secret)> {
        let expiry = try Self.inviteExpiry(days)
        let groups = try await checkedAutoGroups(autoGroupIDs)
        return try await client.create("/api/users/invites", body: [
            "name": .string(name),
            "email": .string(email),
            "role": .string(role),
            "auto_groups": groups,
            "expires_in": expiry,
        ]) { answer in
            guard let invite = UserInvite(raw: answer), let token = Secret(answer["invite_token"]) else { return nil }
            return (invite, token: token)
        }
    }

    /// The old link stops working at once, after `.outcomeUnknown` it may have.
    /// Throws `.unexpectedResponse` without writing for days outside `inviteDays`.
    public func renewInvite(
        id: String,
        days: Int
    ) async throws(APIError) -> CreateOutcome<(expiresAt: Date?, token: Secret)> {
        try await client.create(Self.invitePath(id) + "/regenerate", body: ["expires_in": Self.inviteExpiry(days)]) { answer in
            Secret(answer["invite_token"]).map { (expiresAt: answer["invite_expires_at"]?.date, token: $0) }
        }
    }

    /// After `.outcomeUnknown` and `.serverFailure` the invite may be gone all the same, so load again.
    public func deleteInvite(id: String) async throws(APIError) {
        _ = try await client.write(.delete, Self.invitePath(id), body: nil)
    }

    // MARK: - Access tokens

    public func tokens(of userID: String) async throws(APIError) -> ModelList<AccessToken> {
        let answer = try await client.get(Self.path(userID) + "/tokens")
        // The server writes null for a user without tokens.
        return try ModelList(raw: answer == .null ? .array([]) : answer)
    }

    /// Throws `.unexpectedResponse` without writing for days outside `tokenDays`.
    public func createToken(
        for userID: String,
        name: String,
        days: Int
    ) async throws(APIError) -> CreateOutcome<(AccessToken, token: Secret)> {
        guard !client.isReadOnly else { throw .readOnly }
        guard Self.tokenDays.contains(days) else { throw .unexpectedResponse }
        // Days here, seconds for an invite.
        return try await client.create(Self.path(userID) + "/tokens", body: [
            "name": .string(name),
            "expires_in": .int(Int64(days)),
        ]) { answer in
            guard let token = answer["personal_access_token"].flatMap(AccessToken.init), let secret = Secret(answer["plain_token"])
            else { return nil }
            return (token, token: secret)
        }
    }

    /// After `.outcomeUnknown` and `.serverFailure` the token may be gone all the same, so load again.
    public func deleteToken(_ id: String, of userID: String) async throws(APIError) {
        _ = try await client.write(.delete, Self.path(userID) + "/tokens/" + APIClient.pathComponent(id), body: nil)
    }

    // MARK: - The own password

    /// `.rejected` has the server's reason, a wrong old password is one. It keeps the old password then.
    /// After `.outcomeUnknown` and `.serverFailure` either of the two may be the right one.
    /// Throws `.unexpectedResponse` without writing for a new password that breaks a `PasswordRule`.
    public func changeOwnPassword(id: String, old: Secret, new: Secret) async throws(APIError) {
        guard !client.isReadOnly else { throw .readOnly }
        guard PasswordRule.broken(by: new).isEmpty else { throw .unexpectedResponse }
        _ = try await client.write(.put, Self.path(id) + "/password", body: .object([
            "old_password": .string(old.text),
            "new_password": .string(new.text),
        ]))
    }

    // MARK: - Helpers

    /// The server takes All and unknown IDs for new users and invites, only a later change is refused then.
    /// An ID that is not in the list could be All too, so it does not pass.
    private func checkedAutoGroups(_ ids: [String]) async throws(APIError) -> JSONValue {
        guard !client.isReadOnly else { throw .readOnly }
        guard !ids.isEmpty else { return .array([]) }
        let groups = try ModelList<NetBirdGroup>(raw: await client.get("/api/groups")).items
        let allowed = Set(groups.filter { $0.name != nil && !$0.isAll }.map(\.id))
        guard allowed.isSuperset(of: ids) else { throw .unexpectedResponse }
        return RequestShape.once(ids)
    }

    private static func inviteExpiry(_ days: Int) throws(APIError) -> JSONValue {
        guard inviteDays.contains(days) else { throw .unexpectedResponse }
        return .int(Int64(days) * 86_400)
    }

    private static func path(_ id: String) -> String {
        "/api/users/" + APIClient.pathComponent(id)
    }

    private static func invitePath(_ id: String) -> String {
        "/api/users/invites/" + APIClient.pathComponent(id)
    }
}
