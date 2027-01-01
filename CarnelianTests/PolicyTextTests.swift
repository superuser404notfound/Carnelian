import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

/// One rule as the server sends it, from the group servers to the group lab. `users` and `more` start with a comma.
nonisolated func ruleText(
    from: String = #""sources":[{"id":"g-servers","name":"servers","peers_count":1}]"#, to: String = #""destinations":[{"id":"g-lab","name":"lab","peers_count":1}]"#,
    action: String = "accept", protocolName: String = "tcp", isOn: Bool = true, bothWays: Bool = false, more: String = #","ports":["80","443"]"#
) -> String {
    #"{"id":"r","name":"r","description":"","enabled":\#(isOn),"action":"\#(action)","protocol":"\#(protocolName)","bidirectional":\#(bothWays),\#(from),\#(to)\#(more)}"#
}

nonisolated func fullPolicyText(id: String = "x1", name: String = "web", isOn: Bool = true, checks: String = "null", _ rules: String...) -> String {
    #"{"id":"\#(id)","name":"\#(name)","description":"","enabled":\#(isOn),"source_posture_checks":\#(checks),"rules":[\#((rules.isEmpty ? [ruleText(isOn: isOn)] : rules).joined(separator: ","))]}"#
}

func policy(_ text: String = fullPolicyText()) throws -> Policy { try #require(Policy(raw: json(text))) }

private let temporary = ruleText(from: #""sources":null,"sourceResource":{"id":"p1","type":"peer"}"#, protocolName: "netbird-ssh", more: #","ports":["22"]"#)

@Suite(.timeLimit(.minutes(1)))
struct PolicyTextTests {
    private let names = PolicyNames(groups: nil, peers: nil)

    private func groups(_ entries: String...) throws -> ModelList<NetBirdGroup> { try ModelList(raw: json("[\(entries.joined(separator: ","))]")) }
    private func rule(_ text: String) throws -> Policy.Rule { try #require(policy(fullPolicyText(text)).rules?.first) }

    // MARK: On or off

    @Test func aRuleThatIsOffCountsAsOff() throws {
        #expect(try policy().isOn == true)
        #expect(try policy(fullPolicyText(isOn: true, ruleText(isOn: false))).isOn == false)
        #expect(try policy(fullPolicyText(isOn: false, ruleText(isOn: true))).isOn == false)
    }

    @Test func unknownStateIsNotOff() throws {
        #expect(try policy(#"{"id":"x"}"#).isOn == nil)
        #expect(try policy(#"{"id":"x","enabled":true}"#).isOn == nil)
        #expect(try policy(#"{"id":"x","enabled":true,"rules":[]}"#).isOn == nil)
        #expect(try policy(#"{"id":"x","rules":[{"enabled":true}]}"#).isOn == nil)
        #expect(try policy(#"{"id":"x","enabled":true,"rules":[{"enabled":false},{}]}"#).isOn == nil)
        // One word is enough for these.
        #expect(try policy(#"{"id":"x","enabled":false}"#).isOn == false)
        #expect(try policy(#"{"id":"x","enabled":true,"rules":[{"enabled":false}]}"#).isOn == false)
        #expect(try policy(fullPolicyText(ruleText(), ruleText(isOn: false))).isOn == true)
        let list = try ModelList<Policy>(raw: json(#"[{"id":"x","enabled":true}]"#))
        #expect([nil, .on, .off].map(PolicyListModel(list: list, names: names).count) == [1, 0, 0])
    }

    // MARK: Traffic

    @Test func noPortsMeansAll() throws {
        for more in ["", #","ports":[]"#, #","ports":null,"port_ranges":null"#] {
            #expect(text(PolicyText.summary(try rule(ruleText(more: more)))) == "Allows: TCP, all ports")
            #expect(text(PolicyText.ports(PolicyText.portTexts(try rule(ruleText(more: more))))) == "All ports")
        }
        // What cannot be read is not all.
        let broken = try rule(ruleText(more: #","ports":[5]"#))
        #expect(text(PolicyText.summary(broken)) == "Allows: TCP, ports unknown")
        #expect(text(PolicyText.ports(PolicyText.portTexts(broken))) == "Unknown")
    }

    @Test func theTrafficIsNamed() throws {
        #expect(text(PolicyText.summary(try rule(ruleText()))) == "Allows: TCP, ports 80, 443")
        #expect(text(PolicyText.summary(try rule(ruleText(action: "drop", protocolName: "udp", more: #","port_ranges":[{"start":1000,"end":2000}]"#)))) == "Blocks: UDP, port 1000-2000")
        #expect(text(PolicyText.summary(try rule(ruleText(protocolName: "all", more: "")))) == "Allows: All protocols")
        #expect(text(PolicyText.summary(try rule(ruleText(protocolName: "icmp", more: "")))) == "Allows: ICMP")
        #expect(text(PolicyText.summary(try rule(ruleText(protocolName: "netbird-ssh", more: #","ports":["22"]"#)))) == "Allows: NetBird SSH, port 22")
        #expect(text(PolicyText.direction(true)) == "Both ways")
        #expect(text(PolicyText.direction(false)) == "Only from source to destination")
        #expect(text(PolicyText.direction(nil)) == "Unknown")
    }

    @Test func anUnknownProtocolIsShownAsItIs() throws {
        let vnc = try policy(fullPolicyText(ruleText(protocolName: "netbird-vnc", more: "")))
        #expect(text(PolicyText.protocolTitle("netbird-vnc")) == "netbird-vnc")
        #expect(text(PolicyText.protocolTitle(nil)) == "Unknown")
        #expect(text(PolicyText.effect("log")) == "log")
        #expect(vnc.limit == .unknownProtocol("netbird-vnc"))
        #expect(text(PolicyText.reason(try #require(vnc.limit))).hasPrefix("Carnelian does not know the protocol “netbird-vnc”."))
    }

    // MARK: SSH access

    @Test func fullSSHAccessIsNamed() throws {
        let access = PolicyText.sshAccess(try rule(ruleText(protocolName: "netbird-ssh")), names)
        #expect(access == .full)
        #expect(access.map { text(PolicyText.ssh($0)) } == "Full access")
        #expect(PolicyText.sshAccess(try rule(ruleText()), names) == nil)
        // The server can hide a limit to one user here.
        let hidden = PolicyText.sshAccess(try rule(temporary), names)
        #expect(hidden == .hidden)
        #expect(hidden.map { text(PolicyText.ssh($0)) } == "The answer of the server does not show who may sign in. It can be one user only.")
        #expect(PolicyText.sshAccess(try rule(ruleText(protocolName: "netbird-ssh", more: #","authorized_groups":{"g-servers":5}"#)), names) == .unreadable)
    }

    /// Nobody gets in by a policy that is off or blocks. The server sets up the sign-in only on the destinations, also with both ways.
    @Test func fullAccessIsExplainedOnlyWhereItCounts() throws {
        func note(_ rule: String, isOn: Bool? = true) throws -> String? { PolicyText.fullAccessNote(try self.rule(rule), isPolicyOn: isOn).map(text) }
        #expect(try note(ruleText(protocolName: "netbird-ssh")) == "The sources can sign in on the destinations as any user.")
        #expect(try note(ruleText(protocolName: "netbird-ssh", bothWays: true)) == "The sources can sign in on the destinations as any user.")
        #expect(try note(ruleText(action: "drop", protocolName: "netbird-ssh")) == nil)
        #expect(try note(ruleText(protocolName: "netbird-ssh", isOn: false)) == nil)
        #expect(try note(ruleText(protocolName: "netbird-ssh"), isOn: false) == nil)
    }

    /// The note speaks of groups, and the page shows none then.
    @Test func withoutGroupsThereIsNoNoteAboutThem() throws {
        let strange = #","authorized_groups":{"g-old":["root"]}"#
        for (rule, hasNote) in [(ruleText(protocolName: "netbird-ssh", more: strange), true), (temporary.replacing(#","ports":["22"]"#, with: strange), false)] {
            let policy = try policy(fullPolicyText(rule)), shown = try #require(policy.rules?.first)
            #expect(PolicyText.strangeUsersNote(shown, of: policy) != nil)
            #expect((PolicyText.note(try #require(PolicyText.sshAccess(shown, names)), shown, of: policy) != nil) == hasNote)
        }
    }

    @Test func usersOutsideTheSourcesAreNotOverstated() throws {
        func strange(action: String = "accept", isOn: Bool = true) -> String {
            ruleText(action: action, protocolName: "netbird-ssh", isOn: isOn, more: #","ports":["22"],"authorized_groups":{"g-old":["root"]}"#)
        }
        func note(_ policy: Policy) throws -> String? { PolicyText.strangeUsersNote(try #require(policy.rules?.first), of: policy).map(text) }
        let fact = "At least one of these groups is not a source of this policy.", effect = " Its users may be able to sign in all the same."
        let reason = "It has SSH users for a group that is not one of its sources.", removed = " Saving would remove them."
        let on = try policy(fullPolicyText(strange()))
        #expect(try note(on) == fact + effect)
        #expect(on.limit.map { text(PolicyText.reason($0)) } == reason + " They may be able to sign in all the same." + removed)
        // Off or blocking, nobody signs in by it.
        for raw in [fullPolicyText(isOn: false, strange()), fullPolicyText(strange(isOn: false)), fullPolicyText(strange(action: "drop"))] {
            let idle = try policy(raw)
            #expect(try note(idle) == fact)
            #expect(idle.limit.map { text(PolicyText.reason($0)) } == reason + removed)
        }
        #expect(try note(policy(fullPolicyText(ruleText(protocolName: "netbird-ssh")))) == nil)
        // The server can have left the group out of one of several rules.
        #expect(try note(policy(fullPolicyText(strange(), strange()))) == nil)
    }

    /// Whoever cannot be read is not gone.
    @Test func anUnreadableSideHasLostNobody() throws {
        func changes(_ was: String, _ now: String) throws -> [String] { PolicyText.changes(from: try policy(fullPolicyText(was)), to: try policy(fullPolicyText(now)), names, checks: nil).map(text) }
        let broken = ruleText(from: #""sources":[5]"#), other = ruleText(from: #""sources":[5,{"id":"g-lab","name":"lab"}]"#)
        #expect(try changes(ruleText(), broken) == ["Sources: Unknown"])
        #expect(try changes(ruleText(), other) == ["Sources, added: lab", "Sources: Unknown"])
        #expect(try changes(broken, ruleText()) == ["Sources: servers"])
    }

    @Test func changesInSeveralRulesAreNoticed() throws {
        let line = "One or more of its rules have changed."
        func changes(_ was: String, _ now: String) throws -> [String] { PolicyText.changes(from: try policy(was), to: try policy(now), names, checks: nil).map(text) }
        let two = fullPolicyText(ruleText(), ruleText())
        for other in [
            ruleText(protocolName: "udp"), ruleText(action: "drop"), ruleText(isOn: false), ruleText(bothWays: true), ruleText(more: #","ports":["80"]"#), ruleText(more: #","ports":["80",5]"#),
            ruleText(from: #""sources":null"#), ruleText(to: #""destinations":null,"destinationResource":{"id":"r1","type":"subnet"}"#), ruleText(more: #","ports":["80","443"],"authorized_groups":{"g":[]}"#),
        ] {
            #expect(try changes(two, fullPolicyText(ruleText(), other)) == [line])
        }
        #expect(try changes(two, fullPolicyText()) == [line])
        #expect(try changes(fullPolicyText(), two) == [line])
        // What says nothing about access is no change: the order of ports, the numbers in a group, names.
        let same = ruleText(from: #""sources":[{"id":"g-servers","name":"new","peers_count":7}]"#, more: #","ports":["443","80"]"#)
        #expect(try changes(two, fullPolicyText(ruleText(), same)) == [])
        // One rule is still told part by part, but nothing gets lost.
        #expect(try changes(fullPolicyText(), fullPolicyText(ruleText(more: ""))) == ["Ports: All ports"])
        #expect(try changes(fullPolicyText(ruleText(from: #""sources":[5]"#)), fullPolicyText(ruleText(from: #""sources":[6]"#))) == [line])
    }

    @Test func anyUserIsSpelledOut() throws {
        let sources = #""sources":[{"id":"g-servers","name":"servers"},{"id":"g-ops","name":"ops"}]"#
        let access = PolicyText.sshAccess(try rule(ruleText(from: sources, protocolName: "netbird-ssh", more: #","authorized_groups":{"g-servers":[],"g-ops":["root","deploy"]}"#)), names)
        #expect(access == .limited([PolicyText.Entry(group: "ops", users: ["deploy", "root"]), PolicyText.Entry(group: "servers", users: [])]))
        #expect(access.map { text(PolicyText.ssh($0)) } == "ops: deploy, root; servers: any user")
    }

    // MARK: Limits

    @Test func everyLimitHasItsReason() throws {
        for (rules, limit, words) in [
            ([ruleText(), ruleText()], .severalRules, "It has several rules."), ([temporary], .hiddenUser, "It gives SSH access and has a single peer as its source."),
            ([ruleText(from: #""sources":[5]"#)], .unreadable, "The server did not send everything"),
        ] as [([String], PolicyLimit, String)] {
            let one = try policy(#"{"id":"x","name":"n","description":"","enabled":true,"source_posture_checks":null,"rules":[\#(rules.joined(separator: ","))]}"#)
            #expect(one.limit == limit)
            #expect(text(PolicyText.reason(limit)).hasPrefix(words))
        }
        // The server said all of this, so nothing was unreadable.
        for (rule, words) in [
            (ruleText(from: #""sources":null"#), "It has no sources or no destinations."), (ruleText(to: #""destinations":[]"#), "It has no sources or no destinations."),
            (ruleText(protocolName: "netbird-ssh", more: #","ports":["22"],"authorized_groups":{"g-old":["root"]}"#), "It has SSH users for a group that is not one of its sources. They may be able to sign in all the same."),
            // Something else is wrong as well.
            (ruleText(from: #""sources":null"#, more: #","ports":[5]"#), "The server did not send everything"), (ruleText(from: #""x":0"#), "The server did not send everything"),
        ] {
            #expect(text(PolicyText.reason(try #require(policy(fullPolicyText(rule)).limit))).hasPrefix(words))
        }
        #expect(try policy().limit == nil)
        #expect(try policy(#"{"id":"x"}"#).limit == .unreadable)
    }

    // MARK: Sides

    @Test func theSidesHaveTheirPeers() throws {
        let rules = try #require(policy(fullPolicyText(ruleText(from: #""sources":[{"id":"g-a","name":"old"},{"id":"g-b","name":"b"}]"#))).rules)
        // p2 is in both and counts once.
        let known = PolicyNames(groups: try groups(groupText("a", ["p1", "p2"]), groupText("b", ["p2"])), peers: nil)
        let side = known.side(rules, .source)
        #expect(side.members.map(\.name) == ["a", "b"] && side.peerCount == 2)
        #expect(side.members.map(\.isListed) == [true, true])
        // The list of members is cut short.
        #expect(PolicyNames(groups: try groups(groupText("a", ["p1"], count: 9), groupText("b", ["p2"])), peers: nil).side(rules, .source).peerCount == nil)
        // Without the groups there are the names and the numbers of the policy itself.
        let bare = names.side(rules, .destination)
        #expect(bare.members == [PolicySide.Member(id: "g-lab", name: "lab", kind: .group, isListed: false)])
        #expect(bare.peerCount == 1)
        #expect(names.side(rules, .source).peerCount == nil)
        #expect(!names.side([try rule(ruleText(from: #""sources":[5]"#))], .source).isReadable)
    }

    @Test func aResourceSaysWhatItIs() throws {
        let peers = try ModelList<Peer>(raw: json("[\(peerText())]"))
        let side = PolicyNames(groups: nil, peers: peers).side([try rule(temporary)], .source)
        #expect(side.members == [PolicySide.Member(id: "p1", name: "nas", kind: .peer, isListed: true)])
        for (type, title) in [("exit_node", "Exit node"), ("subnet", "Network resource"), ("peer", "Peer")] {
            #expect(PolicyText.kind(type == "peer" ? .peer : .resource(type)).map(text) == title)
        }
        #expect(PolicyText.kind(.group) == nil)
    }

    @Test func aMissingCheckKeepsItsID() throws {
        let list = try ModelList<PostureCheck>(raw: json(#"[{"id":"c1","name":"current client"}]"#))
        #expect(PolicyText.checks(try policy(fullPolicyText(checks: #"["c1","c2"]"#)), list) == ["c2", "current client"])
        #expect(PolicyText.checks(try policy(), list) == [])
        #expect(PolicyText.checks(try policy(#"{"id":"x"}"#), list) == nil)
    }

    // MARK: The list

    @Test func theListIsSearchedByNameAndGroup() throws {
        let list = try ModelList<Policy>(raw: json("[\(fullPolicyText(id: "x1", name: "web")),\(fullPolicyText(id: "x2", name: "Backup", isOn: false, ruleText(to: #""destinations":[{"id":"g-nas","name":"storage"}]"#, isOn: false)))]"))
        func found(_ filter: PolicyFilter) -> [String] { PolicyListModel(list: list, filter: filter, names: names).visible.map(\.id) }
        #expect(found(PolicyFilter()) == ["x2", "x1"])
        #expect(found(PolicyFilter(text: "STOR")) == ["x2"])
        #expect(found(PolicyFilter(text: "web lab")) == ["x1"])
        #expect(found(PolicyFilter(status: .on)) == ["x1"])
        #expect(found(PolicyFilter(status: .off, text: "servers")) == ["x2"])
        #expect(text(PolicyText.fromTo(list.items[0], names)) == "From servers to lab")
        #expect(text(PolicyText.fromTo(try policy(fullPolicyText(ruleText(bothWays: true))), names)) == "Between servers and lab, both ways")
        #expect(text(PolicyText.fromTo(try policy(fullPolicyText(ruleText(from: #""sources":null"#))), names)) == "Sources: Nobody. Destinations: lab.")
        #expect(text(PolicyText.fromTo(try policy(fullPolicyText(ruleText(from: #""sources":[5]"#))), names)) == "Sources: Unknown. Destinations: lab.")
        #expect(text(PolicyText.fromTo(try policy(fullPolicyText(ruleText(to: #""destinations":[]"#, bothWays: true))), names)) == "Sources: servers. Destinations: Nobody. Both ways.")
    }

    @Test func aSideWithoutAnybodyIsNamed() {
        #expect(PolicyNames.End.allCases.map { text(PolicyText.nobody($0)) } == ["The server names no sources here.", "The server names no destinations here."])
    }

    /// Those that could not be read are policies too.
    @Test func noneIsOnlySaidWhenItIsKnown() throws {
        #expect(try ModelList<Policy>(raw: json("[]")).saysThereIsNone)
        #expect(try !ModelList<Policy>(raw: json("[5]")).saysThereIsNone)
        // The last one that could be read was deleted.
        #expect(try !ModelList<Policy>(raw: json("[5,\(fullPolicyText())]")).without(["x1"]).saysThereIsNone)
    }
}
