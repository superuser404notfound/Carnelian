import Foundation
import NetBirdKit
import Testing

private func json(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
}

private func peer(_ text: String) throws -> Peer {
    try #require(Peer(raw: json(text)))
}

@Test func peerNeedsOnlyAnID() throws {
    let peer = try peer(#"{"id":"a"}"#)
    #expect(peer.id == "a")
    #expect(peer.name == nil)
    #expect(peer.isConnected == nil)
    #expect(peer.lastSeen == nil)
    #expect(peer.groups == nil)
    #expect(peer.extraDNSLabels == nil)
}

@Test(arguments: [#"{}"#, #"{"id":5}"#, #"{"id":""}"#, #"{"id":null}"#, "5", "null", "[]"])
func peerWithoutAUsableIDIsRefused(_ text: String) throws {
    #expect(try Peer(raw: json(text)) == nil)
}

@Test func brokenEntryDoesNotEmptyTheList() throws {
    let list = try ModelList<Peer>(raw: json(#"[{"id":"a"},{"name":"no id"},5]"#))
    #expect(list.items.map(\.id) == ["a"])
    #expect(list.skipped == 2)
}

@Test(arguments: [#"{"id":"a"}"#, "null", #""a""#, "5"])
func listThatIsNotAnArrayThrows(_ text: String) throws {
    let value = try json(text)
    #expect(throws: APIError.unexpectedResponse) { try ModelList<Peer>(raw: value) }
}

@Test func wrongFieldTypeIsUnknown() throws {
    let peer = try peer(#"{"id":"a","connected":"yes","name":7,"last_seen":5,"groups":"All","extra_dns_labels":{}}"#)
    #expect(peer.isConnected == nil)
    #expect(peer.name == nil)
    #expect(peer.lastSeen == nil)
    #expect(peer.groups == nil)
    #expect(peer.extraDNSLabels == nil)
}

@Test func readsDates() throws {
    #expect(try peer(#"{"id":"a","last_seen":"2026-12-27T20:12:00Z"}"#).lastSeen == Date(timeIntervalSince1970: 1_798_402_320))
    let fraction = try #require(try peer(#"{"id":"a","last_seen":"2026-12-27T20:12:00.198113429Z"}"#).lastSeen)
    #expect(abs(fraction.timeIntervalSince1970 - 1_798_402_320.198) < 0.001)
    #expect(try peer(#"{"id":"a","last_seen":"2026-12-27T22:12:00+02:00"}"#).lastSeen == Date(timeIntervalSince1970: 1_798_402_320))
    #expect(try peer(#"{"id":"a","last_seen":"0001-01-01T00:00:00Z","last_login":"yesterday"}"#).lastSeen == nil)
    #expect(try peer(#"{"id":"a","last_login":"yesterday"}"#).lastLogin == nil)
}

@Test func recordedPeersDecode() throws {
    let list = try ModelList<Peer>(raw: fixture("peers"))
    #expect(list.items.count == 2)
    #expect(list.skipped == 0)

    let peer = try #require(list.items.first)
    #expect(peer.name == "peer-one")
    #expect(peer.isConnected == true)
    #expect(peer.lastSeen != nil)
    #expect(peer.lastLogin != nil)
    #expect(peer.ip == "100.64.0.1")
    #expect(peer.ipv6 == "2001:db8::1")
    #expect(peer.connectionIP == "192.0.2.1")
    #expect(peer.dnsLabel == "peer-one.netbird.selfhosted")
    #expect(peer.os == "Alpine Linux 3.24.4")
    #expect(peer.version == "0.86.0")
    #expect(peer.uiVersion == "")
    #expect(peer.kernelVersion == "7.0.14-linuxkit")
    #expect(peer.userID == "")
    #expect(peer.countryCode == "")
    #expect(peer.cityName == "")
    #expect(peer.serialNumber == "")
    #expect(peer.extraDNSLabels == [])
    #expect(peer.groups?.map(\.name) == ["All", "servers"])
    #expect(peer.isSSHEnabled == false)
    #expect(peer.isLoginExpired == false)
    #expect(peer.isLoginExpirationEnabled == false)
    #expect(peer.isInactivityExpirationEnabled == false)
    #expect(peer.raw["local_flags"]?["block_inbound"] == .bool(false))
}

@Test func recordedGroupsDecode() throws {
    let list = try ModelList<NetBirdGroup>(raw: fixture("groups"))
    #expect(list.skipped == 0)
    #expect(list.items.map(\.name) == ["All", "servers", "clients", "empty"])
    #expect(list.items.map(\.isAll) == [true, false, false, false])
    #expect(list.items.map(\.peerIDs.count) == [2, 1, 1, 0])
    #expect(list.items.allSatisfy { $0.issued == "api" && $0.resources.isEmpty })
}

@Test func groupReadsResourcesAndKeepsUnknownValues() throws {
    let group = try #require(NetBirdGroup(raw: json(
        #"{"id":"g","issued":"new","peers":[{"id":"p"},3,{}],"resources":[{"id":"r","type":"future"},{"type":"host"}]}"#
    )))
    #expect(group.name == nil)
    #expect(!group.isAll)
    #expect(group.issued == "new")
    #expect(group.peerIDs == ["p"])
    #expect(group.resources == [Resource(id: "r", type: "future")])
}

@Test func recordedPoliciesDecode() throws {
    let list = try ModelList<Policy>(raw: fixture("policies"))
    #expect(list.skipped == 0)
    #expect(list.items.map(\.name) == ["Default", "web"])

    let web = try #require(list.items.last)
    #expect(web.isEnabled == true)
    #expect(web.description == "HTTP and HTTPS")
    #expect(web.postureCheckIDs == [])
    let rule = try #require(web.rules.first)
    #expect(rule.isEnabled == true)
    #expect(rule.action == "accept")
    #expect(rule.isBidirectional == false)
    #expect(rule.protocolName == "tcp")
    #expect(rule.ports == ["80", "443"])
    #expect(rule.portRanges == [])
    #expect(rule.sourceGroupIDs == ["dcon24a1hlvs73c3vk8g"])
    #expect(rule.destinationGroupIDs == ["dcon24a1hlvs73c3vk70"])
    #expect(rule.sourceResource == nil)
    #expect(rule.destinationResource == nil)
    #expect(rule.authorizedGroups == nil)
}

@Test func policyReadsResourcesRangesAndSSHUsers() throws {
    let policy = try #require(Policy(raw: json("""
        {"id":"p","source_posture_checks":["c"],"rules":[
          {"protocol":"netbird-ssh","sourceResource":{"id":"r","type":"peer"},"destinationResource":{"id":"s"},
           "port_ranges":[{"start":1,"end":9},{"start":"1","end":2},7],
           "authorized_groups":{"a":["root"],"b":[],"c":null}},
          "not a rule"
        ]}
        """)))
    #expect(policy.name == nil)
    #expect(policy.isEnabled == nil)
    #expect(policy.postureCheckIDs == ["c"])
    #expect(policy.rules.count == 1)
    let rule = try #require(policy.rules.first)
    #expect(rule.protocolName == "netbird-ssh")
    #expect(rule.sourceResource == Resource(id: "r", type: "peer"))
    #expect(rule.destinationResource == Resource(id: "s", type: nil))
    #expect(rule.portRanges == [PortRange(start: 1, end: 9)])
    #expect(rule.authorizedGroups == ["a": ["root"], "b": [], "c": []])
}

// An empty user list means "any system user", so a half-read map must not look like one.
@Test(arguments: [#"{"a":"root"}"#, #"{"a":[1]}"#, #"["a"]"#])
func unreadableSSHUsersAreUnknown(_ users: String) throws {
    let policy = try #require(Policy(raw: json(#"{"id":"p","rules":[{"authorized_groups":\#(users)}]}"#)))
    #expect(policy.rules.first?.authorizedGroups == nil)
}

@Test func recordedCurrentUserMayDoEverything() throws {
    let user = try #require(CurrentUser(raw: fixture("users-current")))
    #expect(!user.permissions.isRestricted)
    for operation in [Permissions.Operation.create, .read, .update, .delete] {
        #expect(user.permissions.allows(operation, "peers"))
    }
}

@Test(arguments: [#"{"id":"u"}"#, #"{"id":"u","permissions":null}"#, #"{"id":"u","permissions":"all"}"#])
func missingPermissionsMeansReadOnly(_ text: String) throws {
    let permissions = try #require(CurrentUser(raw: json(text))).permissions
    #expect(permissions.allows(.read, "peers"))
    #expect(!permissions.allows(.create, "peers"))
    #expect(!permissions.allows(.update, "peers"))
    #expect(!permissions.allows(.delete, "peers"))
    #expect(!permissions.isRestricted)
}

@Test(arguments: [
    #"{}"#, #"{"modules":{"groups":{"read":true}}}"#, #"{"modules":null}"#,
    #"{"modules":{"peers":true}}"#, #"{"modules":{"peers":{"read":"true"}}}"#,
])
func missingModuleIsDenied(_ permissions: String) throws {
    let user = try #require(CurrentUser(raw: json(#"{"id":"u","permissions":\#(permissions)}"#)))
    #expect(!user.permissions.allows(.read, "peers"))
}

@Test func readsTheRestrictedFlag() throws {
    let user = try #require(CurrentUser(raw: json(#"{"id":"u","permissions":{"is_restricted":true,"modules":{}}}"#)))
    #expect(user.permissions.isRestricted)
}
