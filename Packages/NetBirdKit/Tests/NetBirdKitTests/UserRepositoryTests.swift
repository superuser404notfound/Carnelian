import Foundation
import NetBirdKit
import Testing

private func repository(_ transport: ScriptedTransport, isReadOnly: Bool = false) throws -> UserRepository {
    UserRepository(client: APIClient(
        address: try ServerAddress(parsing: "https://netbird.example.com"),
        credential: Credential.token("nbp_test"),
        isReadOnly: isReadOnly,
        transport: transport
    ))
}

private func json(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func user(_ text: String) throws -> User {
    try #require(User(raw: json(text)))
}

private func userText(
    _ id: String = "u1",
    role: String = "user",
    groups: [String] = ["a"],
    blocked: Bool = false,
    pending: Bool = false
) -> String {
    let list = groups.map { "\"\($0)\"" }.joined(separator: ",")
    return #"{"id":"\#(id)","name":"Kim","email":"kim@example.com","role":"\#(role)","status":"active","auto_groups":[\#(list)],"is_blocked":\#(blocked),"pending_approval":\#(pending),"is_service_user":false,"x_future":7}"#
}

private func list(_ users: String...) -> ScriptedTransport.Answer {
    .ok("[" + users.joined(separator: ",") + "]")
}

private let groupList = ScriptedTransport.Answer.ok("[\(groupText("all", ["p"], name: "All")),\(groupText("a", [])),\(groupText("b", []))]")

private func everyPrint(of value: Any) -> String {
    var dumped = ""
    dump(value, to: &dumped)
    return ["\(value)", String(reflecting: value), dumped].joined(separator: "\n")
}

// MARK: - Loading, and what only needs an ID

@Test func loadsUsersInvitesAndTheAccount() async throws {
    let transport = ScriptedTransport([
        list(userText(), "5"), .ok(#"[{"id":"i1"},{}]"#), .ok(#"[{"id":"t1"}]"#),
        .ok(#"[{"id":"acc","settings":{"embedded_idp_enabled":true}}]"#), .ok("[]"),
    ])
    let users = try repository(transport)

    let all = try await users.users()
    #expect(all.items.map(\.id) == ["u1"])
    #expect(all.skipped == 1)
    let invites = try await users.invites()
    #expect(invites.items.map(\.id) == ["i1"])
    #expect(invites.skipped == 1)
    #expect(try await users.tokens(of: "u?1").items.map(\.id) == ["t1"])
    #expect(try await users.account().hasBuiltInLogin == true)
    #expect(await failure { () throws(APIError) in try await users.account() } == .unexpectedResponse)
    #expect(await transport.log == [
        "GET /api/users", "GET /api/users/invites", "GET /api/users/u%3F1/tokens", "GET /api/accounts", "GET /api/accounts",
    ])
}

@Test func noTokensAreAnEmptyList() async throws {
    let tokens = try await repository(ScriptedTransport([.ok("null")])).tokens(of: "u1")
    #expect(tokens.items.isEmpty)
    #expect(tokens.skipped == 0)
}

@Test func theShortWritesGoToTheirPaths() async throws {
    let transport = ScriptedTransport(Array(repeating: .ok("{}"), count: 6))
    let users = try repository(transport)
    try await users.delete(id: "u?1")
    try await users.approve(id: "u?1")
    try await users.reject(id: "u?1")
    try await users.resendInvitation(id: "u?1")
    try await users.deleteInvite(id: "i?1")
    try await users.deleteToken("t?1", of: "u?1")
    #expect(await transport.log == [
        "DELETE /api/users/u%3F1", "POST /api/users/u%3F1/approve", "DELETE /api/users/u%3F1/reject",
        "POST /api/users/u%3F1/invite", "DELETE /api/users/invites/i%3F1", "DELETE /api/users/u%3F1/tokens/t%3F1",
    ])
}

@Test func readOnlyModeChangesNoUser() async throws {
    let users = try repository(ScriptedTransport([]), isReadOnly: true)
    let original = try user(userText())
    let old = Secret("old")
    let new = Secret("Passw0rd!")

    #expect(await failure { () throws(APIError) in
        try await users.save(original, edits: ["role": .string("admin")], overwrite: false)
    } == .readOnly)
    #expect(await failure { () throws(APIError) in
        try await users.createUser(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: ["a"])
    } == .readOnly)
    #expect(await failure { () throws(APIError) in
        try await users.createInvite(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: ["a"], days: 3)
    } == .readOnly)
    #expect(await failure { () throws(APIError) in try await users.createServiceUser(name: "ci", role: "user") } == .readOnly)
    #expect(await failure { () throws(APIError) in try await users.renewInvite(id: "i1", days: 3) } == .readOnly)
    #expect(await failure { () throws(APIError) in try await users.createToken(for: "u1", name: "ci", days: 3) } == .readOnly)
    #expect(await failure { () throws(APIError) in try await users.changeOwnPassword(id: "u1", old: old, new: new) } == .readOnly)
    #expect(await failure { () throws(APIError) in try await users.delete(id: "u1") } == .readOnly)
    #expect(await failure { () throws(APIError) in try await users.approve(id: "u1") } == .readOnly)
    #expect(await failure { () throws(APIError) in try await users.reject(id: "u1") } == .readOnly)
    #expect(await failure { () throws(APIError) in try await users.resendInvitation(id: "u1") } == .readOnly)
    #expect(await failure { () throws(APIError) in try await users.deleteInvite(id: "i1") } == .readOnly)
    #expect(await failure { () throws(APIError) in try await users.deleteToken("t1", of: "u1") } == .readOnly)
}

@Test func aUserChangePastItsDeadlineIsNotSent() async throws {
    let users = try repository(ScriptedTransport([])).limited(by: WriteDeadline(.now - .seconds(1)))
    #expect(await failure { () throws(APIError) in try await users.delete(id: "u1") } == .deadlinePassed)
    #expect(await failure { () throws(APIError) in try await users.createServiceUser(name: "ci", role: "user") } == .deadlinePassed)
}

// MARK: - Saving

@Test func aSaveSendsAllThreeFields() async throws {
    // Somebody else added the group b meanwhile.
    let transport = ScriptedTransport([
        list(userText("u0"), userText(groups: ["a", "b"])), .ok(userText(role: "admin", groups: ["a", "b"])),
    ])
    let outcome = try await repository(transport)
        .save(user(userText()), edits: ["role": .string("admin")], overwrite: false)

    guard case .saved(let saved) = outcome else { Issue.record("\(outcome)"); return }
    #expect(saved.role == "admin")
    #expect(await transport.log == ["GET /api/users", "PUT /api/users/u1"])
    #expect(await transport.bodies == [try json(#"{"role":"admin","auto_groups":["a","b"],"is_blocked":false,"x_future":7}"#)])
}

@Test func aBlockedUserStaysBlocked() async throws {
    // Blocked after the page was opened.
    let transport = ScriptedTransport([list(userText(blocked: true)), .ok(userText(role: "admin", blocked: true))])
    let outcome = try await repository(transport)
        .save(user(userText()), edits: ["role": .string("admin")], overwrite: false)

    guard case .saved = outcome else { Issue.record("\(outcome)"); return }
    #expect(await transport.bodies.first?["is_blocked"] == .bool(true))
}

/// The server unblocks a pending user without a word, so its other fields do not matter.
@Test(arguments: [true, false])
func aPendingUserIsNeverSaved(_ blocked: Bool) async throws {
    let transport = ScriptedTransport([list(userText(blocked: blocked, pending: true))])
    let users = try repository(transport)
    let original = try user(userText())
    #expect(await failure { () throws(APIError) in
        try await users.save(original, edits: ["role": .string("admin")], overwrite: true)
    } == .unexpectedResponse)
    #expect(await transport.log == ["GET /api/users"])
}

@Test func aUserWithoutIsBlockedIsNotSaved() async throws {
    let transport = ScriptedTransport([.ok(#"[{"id":"u1","name":"Kim","role":"user","auto_groups":["a"],"pending_approval":false}]"#)])
    let users = try repository(transport)
    let original = try user(userText())
    #expect(await failure { () throws(APIError) in
        try await users.save(original, edits: ["role": .string("admin")], overwrite: true)
    } == .unexpectedResponse)
    #expect(await transport.log == ["GET /api/users"])
}

@Test func aUserWhoIsGoneIsNotFound() async throws {
    let users = try repository(ScriptedTransport([list(userText("u2"))]))
    let original = try user(userText())
    #expect(await failure { () throws(APIError) in
        try await users.save(original, edits: ["role": .string("admin")], overwrite: false)
    } == .notFound)
}

@Test(arguments: [["name": .string("x")], ["role": .null], ["is_blocked": .null], ["auto_groups": .string("a")]] as [[String: JSONValue]])
func onlyTheThreeFieldsCanBeEdited(_ edits: [String: JSONValue]) async throws {
    let users = try repository(ScriptedTransport([]))
    let original = try user(userText())
    #expect(await failure { () throws(APIError) in
        try await users.save(original, edits: edits, overwrite: false)
    } == .unexpectedResponse)
}

@Test func anErrorAfterSavingIsStillSaved() async throws {
    let transport = ScriptedTransport([list(userText()), .status(500), list(userText(role: "admin"))])
    let outcome = try await repository(transport)
        .save(user(userText()), edits: ["role": .string("admin")], overwrite: false)

    guard case .saved(let saved) = outcome else { Issue.record("\(outcome)"); return }
    #expect(saved.role == "admin")
    #expect(await transport.log == ["GET /api/users", "PUT /api/users/u1", "GET /api/users"])
}

@Test func anErrorWithoutTheChangeIsRefused() async throws {
    let transport = ScriptedTransport([list(userText()), .status(500), list(userText())])
    let outcome = try await repository(transport)
        .save(user(userText()), edits: ["role": .string("admin")], overwrite: false)
    guard case .refused(.serverFailure(status: 500)) = outcome else { Issue.record("\(outcome)"); return }
}

@Test func anErrorThatCannotBeCheckedIsUnknown() async throws {
    let transport = ScriptedTransport([list(userText()), .status(500), .failure(.timedOut)])
    let outcome = try await repository(transport)
        .save(user(userText()), edits: ["role": .string("admin")], overwrite: false)
    guard case .outcomeUnknown(current: nil) = outcome else { Issue.record("\(outcome)"); return }
}

/// Lost, or accepted without showing the change.
@Test(arguments: [.failure(.timedOut), .status(502), .ok("{}"), .ok(userText()), .ok(userText("u2", role: "admin"))] as [ScriptedTransport.Answer])
func anUnclearAnswerAboutAUserAsksAgain(_ answer: ScriptedTransport.Answer) async throws {
    let transport = ScriptedTransport([list(userText()), answer, list(userText(role: "admin"))])
    let outcome = try await repository(transport)
        .save(user(userText()), edits: ["role": .string("admin")], overwrite: false)
    guard case .outcomeUnknown(let current) = outcome else { Issue.record("\(outcome)"); return }
    #expect(current?.role == "admin")
    #expect(await transport.log == ["GET /api/users", "PUT /api/users/u1", "GET /api/users"])
}

@Test func aRefusedUserIsNotRepeated() async throws {
    let transport = ScriptedTransport([list(userText()), .status(422)])
    let outcome = try await repository(transport)
        .save(user(userText()), edits: ["role": .string("king")], overwrite: false)
    guard case .refused(.rejected(message: "")) = outcome else { Issue.record("\(outcome)"); return }

    let users = try repository(ScriptedTransport([list(userText()), .status(403)]))
    let original = try user(userText())
    #expect(await failure { () throws(APIError) in
        try await users.save(original, edits: ["role": .string("owner")], overwrite: false)
    } == .forbidden)
}

@Test func groupsChangedByBothAreAConflict() async throws {
    let mine = JSONValue.array([.string("a"), .string("c")])
    let theirs = JSONValue.array([.string("a"), .string("b")])
    let transport = ScriptedTransport([list(userText(groups: ["a", "b"]))])
    let outcome = try await repository(transport).save(user(userText()), edits: ["auto_groups": mine], overwrite: false)

    guard case .conflict(let fields) = outcome else { Issue.record("\(outcome)"); return }
    #expect(fields == [FieldConflict(field: "auto_groups", mine: mine, theirs: theirs)])
    #expect(await transport.log == ["GET /api/users"])

    let again = ScriptedTransport([list(userText(groups: ["a", "b"])), .ok(userText(groups: ["a", "c"]))])
    let forced = try await repository(again).save(user(userText()), edits: ["auto_groups": mine], overwrite: true)
    guard case .saved = forced else { Issue.record("\(forced)"); return }
    #expect(await again.bodies.first?["auto_groups"] == mine)
}

@Test func nothingNewSendsNoPUT() async throws {
    let transport = ScriptedTransport([list(userText(role: "admin"))])
    let outcome = try await repository(transport)
        .save(user(userText()), edits: ["role": .string("admin"), "is_blocked": .bool(false)], overwrite: false)
    guard case .saved = outcome else { Issue.record("\(outcome)"); return }
    #expect(await transport.log == ["GET /api/users"])
}

// MARK: - Creating

@Test func theRawUserKeepsNoPassword() async throws {
    let answer = #"{"id":"u1","name":"Kim","password":"s3cret"}"#
    let transport = ScriptedTransport([groupList, .ok(answer)])
    let outcome = try await repository(transport)
        .createUser(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: ["a", "b", "a"])

    guard case .created((let user, let password)) = outcome else { Issue.record("\(outcome)"); return }
    #expect(user.raw["password"] == nil)
    #expect(password?.text == "s3cret")
    #expect(!everyPrint(of: outcome).contains("s3cret"))
    #expect(await transport.log == ["GET /api/groups", "POST /api/users"])
    #expect(await transport.bodies == [try json(
        #"{"name":"Kim","email":"kim@example.com","role":"user","auto_groups":["a","b"],"is_service_user":false}"#
    )])
}

/// Another login service sends the person a mail and shows no password.
@Test func aUserWithoutAPasswordIsStillCreated() async throws {
    let outcome = try await repository(ScriptedTransport([.ok(#"{"id":"u1","password":""}"#)]))
        .createUser(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: [])
    guard case .created((_, password: nil)) = outcome else { Issue.record("\(outcome)"); return }
}

@Test func createsAServiceUserWithoutGroups() async throws {
    let transport = ScriptedTransport([.ok(#"{"id":"s1","name":"ci","is_service_user":true}"#)])
    let outcome = try await repository(transport).createServiceUser(name: "ci", role: "admin")
    guard case .created(let user) = outcome else { Issue.record("\(outcome)"); return }
    #expect(user.isServiceUser == true)
    #expect(await transport.log == ["POST /api/users"])
    #expect(await transport.bodies == [try json(#"{"name":"ci","role":"admin","auto_groups":[],"is_service_user":true}"#)])
}

@Test func invitesKeepTheirTokenApart() async throws {
    let transport = ScriptedTransport([
        .ok(#"{"id":"i1","name":"Kim","invite_token":"s3cret"}"#),
        .ok(#"{"invite_token":"s3cret","invite_expires_at":"2027-01-01T08:19:42.7Z"}"#),
    ])
    let users = try repository(transport)
    let created = try await users.createInvite(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: [], days: 1)
    guard case .created((let invite, let token)) = created else { Issue.record("\(created)"); return }
    #expect(invite.raw["invite_token"] == nil)
    #expect(token.text == "s3cret")
    let renewed = try await users.renewInvite(id: "i?1", days: 30)
    guard case .created((let expiresAt, let next)) = renewed else { Issue.record("\(renewed)"); return }
    #expect(expiresAt != nil)
    #expect(next.text == "s3cret")
    #expect(!everyPrint(of: [created, renewed] as [Any]).contains("s3cret"))
    #expect(await transport.log == ["POST /api/users/invites", "POST /api/users/invites/i%3F1/regenerate"])
}

@Test func aNewTokenKeepsItsSecretApart() async throws {
    let outcome = try await repository(ScriptedTransport([
        .ok(#"{"plain_token":"s3cret","personal_access_token":{"id":"t1","name":"ci"}}"#),
    ])).createToken(for: "u1", name: "ci", days: 30)
    guard case .created((let token, let secret)) = outcome else { Issue.record("\(outcome)"); return }
    #expect(token.name == "ci")
    #expect(secret.text == "s3cret")
    #expect(!everyPrint(of: outcome).contains("s3cret"))
}

@Test(arguments: [
    #"{"id":"x","personal_access_token":{"id":"x"},"invite_expires_at":"2027-01-01T08:19:42Z"}"#,
    #"{"id":"x","personal_access_token":{"id":"x"},"plain_token":"","invite_token":""}"#,
])
func aSuccessWithoutASecretIsUnknown(_ answer: String) async throws {
    let users = try repository(ScriptedTransport(Array(repeating: .ok(answer), count: 3)))
    let token = try await users.createToken(for: "u1", name: "ci", days: 3)
    guard case .outcomeUnknown = token else { Issue.record("\(token)"); return }
    let invite = try await users.createInvite(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: [], days: 3)
    guard case .outcomeUnknown = invite else { Issue.record("\(invite)"); return }
    let renewed = try await users.renewInvite(id: "i1", days: 3)
    guard case .outcomeUnknown = renewed else { Issue.record("\(renewed)"); return }
}

/// A server that fails may have made it all the same.
@Test(arguments: [.failure(.timedOut), .status(502), .status(500), .ok("")] as [ScriptedTransport.Answer])
func nothingIsCreatedTwice(_ answer: ScriptedTransport.Answer) async throws {
    let transport = ScriptedTransport(Array(repeating: answer, count: 5))
    let users = try repository(transport)
    let service = try await users.createServiceUser(name: "ci", role: "user")
    guard case .outcomeUnknown = service else { Issue.record("\(service)"); return }
    let person = try await users.createUser(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: [])
    guard case .outcomeUnknown = person else { Issue.record("\(person)"); return }
    let invite = try await users.createInvite(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: [], days: 3)
    guard case .outcomeUnknown = invite else { Issue.record("\(invite)"); return }
    let renewed = try await users.renewInvite(id: "i1", days: 3)
    guard case .outcomeUnknown = renewed else { Issue.record("\(renewed)"); return }
    let token = try await users.createToken(for: "u1", name: "ci", days: 3)
    guard case .outcomeUnknown = token else { Issue.record("\(token)"); return }
    #expect(await transport.requests.count == 5)
}

@Test func aTakenEmailIsThrown() async throws {
    let users = try repository(ScriptedTransport([.status(409)]))
    #expect(await failure { () throws(APIError) in
        try await users.createInvite(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: [], days: 3)
    } == .rejected(message: ""))
}

/// The server takes All here, and IDs that do not exist. "x" could be a group All that the list does not show.
@Test(arguments: ["all", "x"])
func allIsNeverAnAutoGroup(_ id: String) async throws {
    let transport = ScriptedTransport([groupList, groupList])
    let users = try repository(transport)
    #expect(await failure { () throws(APIError) in
        try await users.createUser(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: ["a", id])
    } == .unexpectedResponse)
    #expect(await failure { () throws(APIError) in
        try await users.createInvite(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: [id], days: 3)
    } == .unexpectedResponse)
    #expect(await transport.log == ["GET /api/groups", "GET /api/groups"])
}

@Test func daysBecomeSeconds() async throws {
    let transport = ScriptedTransport(Array(repeating: .ok("{}"), count: 3))
    let users = try repository(transport)
    _ = try await users.createInvite(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: [], days: 3)
    _ = try await users.renewInvite(id: "i1", days: 3)
    _ = try await users.createToken(for: "u1", name: "ci", days: 3)
    #expect(await transport.bodies == [
        try json(#"{"name":"Kim","email":"kim@example.com","role":"user","auto_groups":[],"expires_in":259200}"#),
        try json(#"{"expires_in":259200}"#),
        try json(#"{"name":"ci","expires_in":3}"#),
    ])
}

@Test(arguments: [Int.min, -1, 0, 31, 366, Int.max])
func daysOutOfRangeAreNotSent(_ days: Int) async throws {
    let transport = ScriptedTransport(days == 31 ? [.ok("{}")] : [])
    let users = try repository(transport)
    #expect(await failure { () throws(APIError) in
        try await users.createInvite(name: "Kim", email: "kim@example.com", role: "user", autoGroupIDs: ["a"], days: days)
    } == .unexpectedResponse)
    #expect(await failure { () throws(APIError) in try await users.renewInvite(id: "i1", days: days) } == .unexpectedResponse)
    // A token may last a year.
    #expect(await failure { () throws(APIError) in try await users.createToken(for: "u1", name: "ci", days: days) }
        == (days == 31 ? nil : .unexpectedResponse))
}

// MARK: - The own password

@Test func changesTheOwnPassword() async throws {
    let transport = ScriptedTransport([.ok("{}")])
    try await repository(transport).changeOwnPassword(id: "u?1", old: Secret("old"), new: Secret("Passw0rd!"))
    #expect(await transport.log == ["PUT /api/users/u%3F1/password"])
    #expect(await transport.bodies == [try json(#"{"old_password":"old","new_password":"Passw0rd!"}"#)])
}

@Test func aWeakPasswordIsNotSent() async throws {
    let users = try repository(ScriptedTransport([]))
    #expect(await failure { () throws(APIError) in
        try await users.changeOwnPassword(id: "u1", old: Secret("old"), new: Secret("password"))
    } == .unexpectedResponse)
}
