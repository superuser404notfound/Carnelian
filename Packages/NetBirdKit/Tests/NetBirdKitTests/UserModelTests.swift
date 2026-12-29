import Foundation
@testable import NetBirdKit
import Testing

private func json(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func fixture<M: RawModel>(_ name: String) throws -> ModelList<M> {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try ModelList(raw: JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)))
}

private func everyPrint(of value: Any) -> String {
    var dumped = ""
    dump(value, to: &dumped)
    return ["\(value)", String(reflecting: value), dumped].joined(separator: "\n")
}

// MARK: - Models

@Test func onlyAWholeUserIsEditable() throws {
    let whole = try #require(User(raw: json(#"{"id":"u","role":"user","auto_groups":[],"is_blocked":false}"#)))
    #expect(whole.isEditable)
    for field in ["role", "auto_groups", "is_blocked"] {
        guard case .object(var raw) = whole.raw else { return }
        raw[field] = nil
        #expect(try #require(User(raw: .object(raw))).isEditable == false)
    }
}

@Test func readsTheRecordedUsers() throws {
    let list: ModelList<User> = try fixture("users")
    #expect(list.skipped == 0)
    #expect(list.items.map(\.role) == ["user", "network_admin", "user", "admin", "owner"])
    #expect(list.items.map(\.status) == ["blocked", "active", "blocked", "active", "active"])
    #expect(list.items.map(\.isPending) == [true, false, false, false, false])
    #expect(list.items.map(\.isBlocked) == [true, false, true, false, false])
    #expect(list.items.map(\.isServiceUser) == [false, false, false, true, false])
    #expect(list.items.map(\.isCurrent) == [false, false, false, false, true])
    #expect(list.items.map(\.loginSourceID) == ["local", "local", "local", nil, "local"])
    #expect(list.items.allSatisfy { $0.issued == "api" && $0.lastLogin == nil })
}

@Test func whatAUserLacksIsUnknown() throws {
    let user = try #require(User(raw: json(#"{"id":"u1","is_blocked":"no","last_login":"2026-12-29T08:19:42.8Z"}"#)))
    #expect(user.isBlocked == nil)
    #expect(user.isPending == nil)
    #expect(user.isServiceUser == nil)
    #expect(user.isCurrent == nil)
    #expect(user.role == nil)
    #expect(user.lastLogin != nil)
}

@Test func readsTheRecordedInvites() throws {
    let list: ModelList<UserInvite> = try fixture("invites")
    let invite = try #require(list.items.first)
    #expect(list.items.count == 2)
    #expect(invite.name == "Ivy Invited")
    #expect(invite.email == "ivy@example.com")
    #expect(invite.role == "user")
    #expect(invite.autoGroupIDs == ["c0fixture00000000004"])
    #expect(invite.isExpired == false)
    #expect(try #require(invite.expiresAt) > #require(invite.createdAt))
}

@Test func readsTheRecordedTokens() throws {
    let list: ModelList<AccessToken> = try fixture("tokens")
    #expect(list.items.map(\.name) == ["deploy", "backup"])
    #expect(list.items.map { $0.lastUsed != nil } == [true, false])
    #expect(list.items.allSatisfy { $0.expiresAt != nil && $0.createdAt != nil })
}

// MARK: - Secrets

@Test func secretsHideThemselves() throws {
    let secret = Secret("s3cret")
    #expect(secret.text == "s3cret")
    #expect(secret.description == "Secret(hidden)")
    #expect(secret.debugDescription == "Secret(hidden)")
    #expect(Mirror(reflecting: secret).children.isEmpty)
    #expect(!everyPrint(of: secret).contains("s3cret"))
    // The way a repository hands them out.
    let user = try #require(User(raw: json(#"{"id":"u1"}"#)))
    #expect(!everyPrint(of: CreateOutcome.created((user, password: Optional(secret)))).contains("s3cret"))
}

@Test func modelsDropTheSecretOfTheirAnswer() throws {
    let user = try #require(User(raw: json(#"{"id":"u1","password":"s3cret"}"#)))
    let invite = try #require(UserInvite(raw: json(#"{"id":"i1","invite_token":"s3cret"}"#)))
    #expect(!everyPrint(of: [user, invite] as [Any]).contains("s3cret"))
}

@Test(arguments: [
    ("Passw0rd!", []),
    ("Pässw0rd ", []),
    ("Pass0r!", [.length]),
    ("Password!", [.digit]),
    ("passw0rd!", [.capital]),
    ("Passw0rdä", [.special]),
    ("", [.length, .digit, .capital, .special]),
] as [(String, [PasswordRule])])
func passwordRules(_ password: String, _ broken: [PasswordRule]) {
    #expect(PasswordRule.broken(by: Secret(password)) == broken)
}

// MARK: - The request

@Test func userRequestShape() throws {
    let user = try json("""
    {"id":"u1","name":"Kim","email":"kim@example.com","role":"user","status":"active","auto_groups":["a","b","a"],
     "is_blocked":false,"is_current":false,"is_service_user":false,"issued":"api","idp_id":"local","permissions":{},
     "pending_approval":false,"last_login":"0001-01-01T00:00:00Z","x_future":7}
    """)
    #expect(RequestShape.user.request(from: user)
        == (try json(#"{"role":"user","auto_groups":["a","b"],"is_blocked":false,"x_future":7}"#)))
    // The server refuses null here, although it means an empty list everywhere else.
    #expect(RequestShape.user.request(from: try json(#"{"role":"user","auto_groups":null,"is_blocked":true}"#))
        == (try json(#"{"role":"user","auto_groups":[],"is_blocked":true}"#)))
}

@Test func aUserNeedsNoNameToBeComplete() throws {
    #expect(RequestShape.user.isComplete(try json(#"{"role":"user","auto_groups":null,"is_blocked":true}"#)))
    #expect(!RequestShape.user.isComplete(try json(#"{"auto_groups":[],"is_blocked":true}"#)))
    #expect(!RequestShape.user.isComplete(try json(#"{"role":"user","is_blocked":true}"#)))
    #expect(!RequestShape.user.isComplete(try json(#"{"role":"user","auto_groups":[5],"is_blocked":true}"#)))
    #expect(!RequestShape.user.isComplete(try json(#"{"role":"user","auto_groups":[]}"#)))
}
