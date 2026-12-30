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
    #expect(list.items.map { $0.peerIDs?.count } == [2, 1, 1, 0])
    #expect(list.items.allSatisfy { $0.issued == "api" && $0.resources == [] })
}

@Test func groupReadsResourcesAndKeepsUnknownValues() throws {
    let group = try #require(NetBirdGroup(raw: json(
        #"{"id":"g","issued":"new","peers":[{"id":"p"}],"resources":[{"id":"r","type":"future"}]}"#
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
    #expect(list.items.map(\.name) == ["Default", "admin ssh", "web"])
    #expect(list.items[1].postureCheckIDs == ["c0fixture00000000020"])
    #expect(list.items[1].rules?.first?.authorizedGroups == ["dcon24a1hlvs73c3vk8g": ["root", "deploy"]])

    let web = try #require(list.items.last)
    #expect(web.isEnabled == true)
    #expect(web.description == "HTTP and HTTPS")
    #expect(web.postureCheckIDs == [])
    let rule = try #require(web.rules?.first)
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
    #expect(rule.authorizedGroups == [:])
    for policy in list.items {
        for rule in try #require(policy.rules) {
            #expect(rule.ports != nil && rule.portRanges != nil)
            #expect(rule.sourceGroupIDs != nil && rule.destinationGroupIDs != nil)
        }
        #expect(policy.postureCheckIDs != nil)
    }
}

@Test func policyReadsResourcesRangesAndSSHUsers() throws {
    let policy = try #require(Policy(raw: json("""
        {"id":"p","source_posture_checks":["c"],"rules":[
          {"protocol":"netbird-ssh","sourceResource":{"id":"r","type":"peer"},"destinationResource":{"id":"s"},
           "port_ranges":[{"start":1,"end":9}],
           "authorized_groups":{"a":["root"],"b":[],"c":null}}
        ]}
        """)))
    #expect(policy.name == nil)
    #expect(policy.isEnabled == nil)
    #expect(policy.postureCheckIDs == ["c"])
    #expect(policy.rules?.count == 1)
    let rule = try #require(policy.rules?.first)
    #expect(rule.protocolName == "netbird-ssh")
    #expect(rule.sourceResource == Resource(id: "r", type: "peer"))
    #expect(rule.destinationResource == Resource(id: "s", type: nil))
    #expect(rule.portRanges == [PortRange(start: 1, end: 9)])
    #expect(rule.authorizedGroups == ["a": ["root"], "b": [], "c": []])
}

// An empty user list means "any system user", so a half-read map must not look like one.
@Test(arguments: [#"{"a":"root"}"#, #"{"a":[1]}"#, #"{"a":["root"],"b":5}"#, #"["a"]"#, #""a""#])
func unreadableSSHUsersAreUnknown(_ users: String) throws {
    let policy = try #require(Policy(raw: json(#"{"id":"p","rules":[{"authorized_groups":\#(users)}]}"#)))
    let rule = try #require(policy.rules?.first)
    #expect(rule.authorizedGroups == nil)
}

private func rule(_ fields: String) throws -> Policy.Rule {
    let policy = try #require(Policy(raw: json(#"{"id":"p","rules":[{\#(fields)}]}"#)))
    return try #require(policy.rules?.first)
}

@Test(arguments: ["", #""authorized_groups":null"#])
func absentSSHUsersAreAnEmptyMap(_ fields: String) throws {
    #expect(try rule(fields).authorizedGroups == [:])
}

@Test(arguments: ["", #""ports":null,"port_ranges":null,"sources":null,"destinations":null"#])
func listsLeftOutOfARuleAreEmpty(_ fields: String) throws {
    let rule = try rule(fields)
    #expect(rule.ports == [])
    #expect(rule.portRanges == [])
    #expect(rule.sourceGroupIDs == [])
    #expect(rule.destinationGroupIDs == [])
}

// No ports means all ports in NetBird, so a list that cannot be read must not look empty.
@Test(arguments: [#"[80]"#, #""80""#, #"["80",443]"#, "{}"])
func unreadablePortsAreUnknown(_ ports: String) throws {
    #expect(try rule(#""ports":\#(ports)"#).ports == nil)
}

@Test(arguments: [#"[{"start":1,"end":9},{"start":"1","end":2}]"#, #"[{"start":1}]"#, "[7]", "7"])
func unreadablePortRangesAreUnknown(_ ranges: String) throws {
    #expect(try rule(#""port_ranges":\#(ranges)"#).portRanges == nil)
}

@Test(arguments: [#"[{"id":"g"},{"name":"no id"}]"#, #"[{"id":"g"},"h"]"#, #""g""#])
func unreadableSourcesAndDestinationsAreUnknown(_ groups: String) throws {
    #expect(try rule(#""sources":\#(groups)"#).sourceGroupIDs == nil)
    #expect(try rule(#""destinations":\#(groups)"#).destinationGroupIDs == nil)
}

@Test(arguments: [
    #"{"id":"p"}"#, #"{"id":"p","rules":null}"#, #"{"id":"p","rules":"all"}"#,
    #"{"id":"p","rules":[{},"not a rule"]}"#,
])
func unreadableRulesAreUnknown(_ text: String) throws {
    #expect(try #require(Policy(raw: json(text))).rules == nil)
}

@Test func readsAbsentAndUnreadablePostureChecksApart() throws {
    func checks(_ fields: String) throws -> [String]? {
        try #require(Policy(raw: json(#"{"id":"p"\#(fields)}"#))).postureCheckIDs
    }
    #expect(try checks("") == [])
    #expect(try checks(#","source_posture_checks":null"#) == [])
    #expect(try checks(#","source_posture_checks":["c",1]"#) == nil)
    #expect(try checks(#","source_posture_checks":"c""#) == nil)
}

@Test func readsGroupListsAllOrNothing() throws {
    func group(_ fields: String) throws -> NetBirdGroup {
        try #require(NetBirdGroup(raw: json(#"{"id":"g"\#(fields)}"#)))
    }
    #expect(try group("").peerIDs == nil)
    #expect(try group("").resources == [])
    #expect(try group(#","peers":null,"resources":null"#).peerIDs == [])
    #expect(try group(#","peers":null,"resources":null"#).resources == [])
    #expect(try group(#","peers":"p","resources":"r""#).peerIDs == nil)
    #expect(try group(#","peers":"p","resources":"r""#).resources == nil)
    #expect(try group(#","peers":[{"id":"p"},3]"#).peerIDs == nil)
    #expect(try group(#","resources":[{"id":"r"},{"type":"host"}]"#).resources == nil)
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
