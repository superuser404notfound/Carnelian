import Foundation
import NetBirdKit
import Testing

private func models<M: RawModel>(_ text: String) throws -> [M] {
    try ModelList<M>(raw: JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))).items
}

private func fixture<M: RawModel>(_ name: String) throws -> [M] {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try ModelList<M>(raw: JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))).items
}

// MARK: - Who uses a group

@Test func usageCountsDisabledPoliciesToo() throws {
    let (usage, isComplete) = GroupUsage.of(group: "g1", policies: try models("""
    [{"id":"x1","name":"off","enabled":false,"rules":[{"enabled":false,"sources":[{"id":"g1"}],"destinations":null}]},
     {"id":"x2","name":"on","enabled":true,"rules":[{"sources":[{"id":"g2"}],"destinations":[{"id":"g1"}]}]},
     {"id":"x3","name":"other","enabled":true,"rules":[{"sources":[{"id":"g2"}],"destinations":[{"id":"g2"}]}]}]
    """), setupKeys: [], users: [])
    #expect(usage == GroupUsage(policyNames: ["off", "on"], setupKeyNames: [], userNames: [], unreadable: 0))
    #expect(isComplete)
}

@Test func usageOfARevokedKeyCounts() throws {
    let usage = GroupUsage.of(group: "c0fixture00000000003", policies: [], setupKeys: try fixture("setup-keys"), users: []).usage
    #expect(usage.setupKeyNames == ["old key"])
    #expect(usage.unreadable == 0)
}

@Test func usageNamesTheUsers() throws {
    let recorded = GroupUsage.of(group: "c0fixture00000000003", policies: [], setupKeys: [], users: try fixture("users")).usage
    #expect(recorded == GroupUsage(policyNames: [], setupKeyNames: [], userNames: ["Nina Network"], unreadable: 0))

    let unnamed = GroupUsage.of(group: "g1", policies: [], setupKeys: [], users: try models("""
    [{"id":"u1","name":"","email":"sam@example.com","auto_groups":["g1"]},{"id":"u2","name":"","email":"","auto_groups":["g1"]}]
    """)).usage
    #expect(unnamed.userNames == ["sam@example.com", "u2"])
}

@Test func aListThatCouldNotBeReadLeavesTheUsageOpen() throws {
    let keys: [SetupKey] = try models(#"[{"id":"k1","name":"lab key","auto_groups":["g1"]}]"#)
    let answers = [
        GroupUsage.of(group: "g1", policies: nil, setupKeys: keys, users: []),
        GroupUsage.of(group: "g1", policies: [], setupKeys: keys, users: nil),
    ]
    #expect(answers.allSatisfy { !$0.isComplete && $0.usage.setupKeyNames == ["lab key"] })
    #expect(!GroupUsage.of(group: "g1", policies: [], setupKeys: nil, users: []).isComplete)
}

@Test func whatCannotBeReadIsCounted() throws {
    let usage = GroupUsage.of(group: "g1", policies: try models("""
    [{"id":"x1","name":"no rules"},
     {"id":"x2","name":"half","rules":[{"sources":"all","destinations":[{"id":"g2"}]}]},
     {"id":"x3","name":"enough","rules":[{"sources":"all","destinations":[{"id":"g1"}]}]}]
    """), setupKeys: try models(#"[{"id":"k1","name":"k"},{"id":"k2","name":"empty","auto_groups":null}]"#),
    users: try models(#"[{"id":"u1","name":"Kim","auto_groups":[7]}]"#)).usage
    #expect(usage == GroupUsage(policyNames: ["enough"], setupKeyNames: [], userNames: [], unreadable: 4))
}

// MARK: - The models behind it

@Test func aSetupKeyNeverShowsItsKey() throws {
    let key: SetupKey = try #require(try models(#"[{"id":"k1","name":"lab","revoked":true,"auto_groups":["g1"],"key":"SECRET-1"}]"#).first)
    #expect(key.name == "lab")
    #expect(key.isRevoked == true)
    #expect(key.autoGroupIDs == ["g1"])
    #expect(key.raw["key"] == nil)
    var dumped = ""
    dump(key, to: &dumped)
    #expect(!(dumped + "\(key)" + String(reflecting: key)).contains("SECRET-1"))
}

@Test func readsTheRecordedAccount() throws {
    let account: Account = try #require(try fixture("accounts").first)
    #expect(account.hasBuiltInLogin == true)
    #expect(account.isLocalLoginDisabled == false)
    #expect(account.movesPeersWithGroups == true)

    let bare: Account = try #require(try models(#"[{"id":"a1"}]"#).first)
    #expect(bare.hasBuiltInLogin == nil)
    #expect(bare.isLocalLoginDisabled == nil)
    #expect(bare.movesPeersWithGroups == nil)
}
