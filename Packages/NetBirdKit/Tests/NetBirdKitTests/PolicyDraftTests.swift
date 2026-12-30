import Foundation
import NetBirdKit
import Testing

/// A policy the way the server shows it. Lists are JSON, nil leaves the field out.
struct PolicyText {
    var name = "web", description = "text"
    var ruleName: String?, ruleDescription: String?
    var enabled = "true", ruleEnabled: String?
    var checks: String? = "null"
    var sources: String? = Self.groups("a"), destinations: String? = Self.groups("b")
    var sourceResource: String?, destinationResource: String?
    var proto = "tcp", action = "accept", bidirectional = "true"
    var ports: String?, ranges: String?, users: String?
    var rules: String?

    static func groups(_ ids: String...) -> String {
        "[" + ids.map { #"{"id":"\#($0)","name":"group \#($0)","peers_count":1,"resources_count":0}"# }.joined(separator: ",") + "]"
    }

    var rule: String {
        let fields: [(String, String?)] = [
            ("id", #""p1""#), ("name", #""\#(ruleName ?? name)""#), ("description", #""\#(ruleDescription ?? description)""#),
            ("enabled", ruleEnabled ?? enabled), ("action", #""\#(action)""#), ("bidirectional", bidirectional),
            ("protocol", #""\#(proto)""#), ("sources", sources), ("destinations", destinations),
            ("sourceResource", sourceResource), ("destinationResource", destinationResource), ("ports", ports),
            ("port_ranges", ranges), ("authorized_groups", users), ("x_rule", "8"),
        ]
        return "{" + fields.compactMap { name, value in value.map { #""\#(name)":\#($0)"# } }.joined(separator: ",") + "}"
    }

    var text: String {
        let checks = checks.map { #""source_posture_checks":\#($0),"# } ?? ""
        return #"{"id":"p1","name":"\#(name)","description":"\#(description)","enabled":\#(enabled),\#(checks)"x_future":7,"rules":\#(rules ?? "[\(rule)]")}"#
    }

    var policy: Policy {
        get throws { try #require(Policy(raw: JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)))) }
    }

    var draft: PolicyDraft {
        get throws { try #require(PolicyDraft(policy)) }
    }

    func with(_ change: (inout Self) -> Void) -> Self {
        var copy = self
        change(&copy)
        return copy
    }

    /// As `POST /peers/{id}/temporary-access` makes it. The server stores its only user too, but does not show it.
    static let temporary = PolicyText().with {
        ($0.proto, $0.bidirectional, $0.ranges) = ("netbird-ssh", "false", #"[{"start":22,"end":22}]"#)
        ($0.sources, $0.sourceResource) = ("null", #"{"id":"temp","type":"peer"}"#)
        ($0.destinations, $0.destinationResource) = ("null", #"{"id":"peer","type":"peer"}"#)
    }

    static let ssh = PolicyText().with {
        ($0.proto, $0.ports, $0.users) = ("netbird-ssh", #"["22"]"#, #"{"a":["root"]}"#)
    }
}

@Suite struct PolicyDraftTests {
    private static func new(_ change: (inout PolicyDraft) -> Void) -> PolicyDraft {
        var draft = PolicyDraft()
        (draft.name, draft.source, draft.destination) = ("web", .groups(["a"]), .groups(["b"]))
        change(&draft)
        return draft
    }

    @Test func aNewDraftAllowsBothWaysButNobodyYet() {
        let draft = PolicyDraft()
        #expect(draft.isEnabled)
        #expect(draft.isBidirectional)
        #expect(draft.protocolName == "all")
        #expect(draft.action == "accept")
        #expect(draft.ssh == .full)
        #expect(draft.problems == [.noName, .noSource, .noDestination])
        #expect(Self.new { _ in }.problems.isEmpty)
        #expect(Self.new { $0.name = " \n" }.problems == [.noName])
    }

    @Test func aPolicyBecomesADraft() throws {
        let draft = try PolicyText.ssh.with {
            $0.sources = PolicyText.groups("a", "c")
            $0.users = #"{"a":["root"],"c":null}"#
            $0.checks = #"["c2","c1"]"#
            $0.bidirectional = "false"
            ($0.destinations, $0.destinationResource) = ("null", #"{"id":"r1","type":"host"}"#)
        }.draft
        #expect(draft.name == "web")
        #expect(draft.description == "text")
        #expect(draft.isEnabled)
        #expect(!draft.isBidirectional)
        #expect(draft.protocolName == PolicyDraft.sshProtocol)
        #expect(draft.source == .groups(["a", "c"]))
        #expect(draft.destination == .resource(id: "r1", type: "host"))
        #expect(draft.ports == [PortRange(start: 22, end: 22)])
        #expect(draft.ssh == .limited(["a": ["root"], "c": []]))
        #expect(draft.postureCheckIDs == ["c1", "c2"])
        #expect(draft.problems.isEmpty)
    }

    @Test func recordedPoliciesAreRepresented() throws {
        let url = try #require(Bundle.module.url(forResource: "policies", withExtension: "json", subdirectory: "Fixtures"))
        let policies = try ModelList<Policy>(raw: JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))).items
        #expect(policies.count == 3)
        for policy in policies { #expect(try #require(PolicyDraft(policy)).problems.isEmpty) }
    }

    @Test func recordedPostureChecksHaveNames() throws {
        let url = try #require(Bundle.module.url(forResource: "posture-checks", withExtension: "json", subdirectory: "Fixtures"))
        let checks = try ModelList<PostureCheck>(raw: JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)))
        #expect(checks.items.map(\.name) == ["current client", "office network"])
        #expect(checks.items.first?.description == "At least this client")
    }

    @Test(arguments: [nil, "null", "[]", #"[{"id":"a"},{"name":"no id"}]"#, #"[{"id":"a"},"b"]"#, #""a""#] as [String?])
    func aPolicyWithoutReadableSourcesIsReadOnly(_ side: String?) throws {
        #expect(PolicyDraft(try PolicyText().with { $0.sources = side }.policy) == nil)
        #expect(PolicyDraft(try PolicyText().with { $0.destinations = side }.policy) == nil)
    }

    /// A resource without a type, one without an ID, and one next to groups.
    @Test func aBrokenResourceIsReadOnly() throws {
        for resource in [#"{"id":"r1"}"#, #"{"type":"host"}"#, #"{"id":"","type":"host"}"#, #""r1""#] {
            #expect(PolicyDraft(try PolicyText().with { ($0.sources, $0.sourceResource) = ("null", resource) }.policy) == nil, "\(resource)")
        }
        let whole = #"{"id":"r1","type":"host"}"#
        #expect(PolicyDraft(try PolicyText().with { $0.sourceResource = whole }.policy) == nil)
        for none in ["null", "[]", nil] {
            #expect(try PolicyText().with { ($0.sources, $0.sourceResource) = (none, whole) }.draft.source == .resource(id: "r1", type: "host"))
        }
    }

    /// Whatever a PUT would reset or send back wrong.
    @Test(arguments: [
        PolicyText().with { $0.checks = nil },
        PolicyText().with { $0.checks = "[5]" },
        PolicyText().with { $0.enabled = "null" },
        PolicyText().with { $0.ruleEnabled = "null" },
        PolicyText().with { $0.bidirectional = "null" },
        PolicyText().with { $0.ports = #"["http"]"# },
        PolicyText().with { $0.ports = "[80]" },
        PolicyText().with { $0.ranges = #"[{"start":80}]"# },
        PolicyText().with { ($0.ports, $0.ranges) = (#"["80"]"#, #"[{"start":90,"end":91}]"#) },
        PolicyText().with { $0.rules = "null" },
        PolicyText().with { $0.rules = "[]" },
        PolicyText().with { $0.rules = "[5]" },
        PolicyText.ssh.with { $0.users = #"{"a":[5]}"# },
    ])
    func anUnreadablePartIsReadOnly(_ text: PolicyText) throws {
        #expect(PolicyDraft(try text.policy) == nil)
    }

    /// They let people in, but not through a source group, so a form would lose them.
    @Test func usersOfNoSourceGroupAreReadOnly() throws {
        #expect(PolicyDraft(try PolicyText.ssh.with { $0.users = #"{"a":["root"],"gone":[]}"# }.policy) == nil)
        #expect(PolicyDraft(try PolicyText.ssh.with {
            ($0.sources, $0.sourceResource) = ("null", #"{"id":"peer","type":"peer"}"#)
        }.policy) == nil)
        #expect(PolicyDraft(try PolicyText.ssh.with { $0.proto = "tcp" }.policy) == nil)
    }

    /// Temporary access lets in one user, and the answer does not say so. A PUT would let everybody in.
    @Test func whatHidesItsUserIsReadOnly() throws {
        #expect(PolicyDraft(try PolicyText.temporary.policy) == nil)
        for proto in ["netbird-vnc", "new-protocol", ""] {
            #expect(PolicyDraft(try PolicyText().with { $0.proto = proto }.policy) == nil, "\(proto)")
        }
        for proto in ["all", "icmp", "tcp", "udp", "netbird-ssh"] {
            #expect(PolicyDraft(try PolicyText().with { $0.proto = proto }.policy) != nil, "\(proto)")
        }
        // Temporary access to a port has no such user.
        #expect(PolicyDraft(try PolicyText.temporary.with { $0.proto = "tcp" }.policy) != nil)
        // The other side does not matter.
        #expect(PolicyDraft(try PolicyText.ssh.with {
            ($0.destinations, $0.destinationResource) = ("null", #"{"id":"peer","type":"peer"}"#)
        }.policy) != nil)
    }

    /// With one of the two off, nothing is allowed.
    @Test func aRuleThatIsOffCountsAsOff() throws {
        #expect(try !PolicyText().with { $0.ruleEnabled = "false" }.draft.isEnabled)
        #expect(try !PolicyText().with { ($0.enabled, $0.ruleEnabled) = ("false", "true") }.draft.isEnabled)
    }

    @Test func aBackwardsRangeIsAProblem() {
        func problems(_ start: Int, _ end: Int, _ proto: String = "tcp") -> Set<PolicyDraft.Problem> {
            Self.new { ($0.protocolName, $0.ports) = (proto, [PortRange(start: 443, end: 443), PortRange(start: start, end: end)]) }.problems
        }
        #expect(problems(90, 80) == [.badRange])
        #expect(problems(80, 90).isEmpty)
        #expect(problems(1, 65_535).isEmpty)
        // The server would make 4464 of the first, and take the second.
        #expect(problems(1, 70_000) == [.badPort])
        #expect(problems(80, 0) == [.badPort, .badRange])
        #expect(problems(0, 0) == [.badPort])
        #expect(problems(65_536, 65_536) == [.badPort])
        #expect(problems(90, 80, "udp") == [.badRange])
        // Not sent.
        #expect(problems(90, 80, "all").isEmpty)
        #expect(problems(90, 80, "icmp").isEmpty)
    }

    @Test func everySourceGroupNeedsItsUsers() {
        func problems(_ source: PolicyDraft.Side, _ users: [String: [String]], _ proto: String = "netbird-ssh") -> Set<PolicyDraft.Problem> {
            Self.new { ($0.protocolName, $0.source, $0.ssh) = (proto, source, .limited(users)) }.problems
        }
        #expect(problems(.groups(["a"]), [:]) == [.noSSHGroup])
        #expect(problems(.groups(["a", "c"]), ["a": []]) == [.noSSHGroup])
        #expect(problems(.groups(["a", "c"]), ["a": [], "c": ["root"]]).isEmpty)
        // The last one left the sources.
        #expect(problems(.groups(["c"]), ["a": ["root"]]) == [.noSSHGroup])
        #expect(problems(.resource(id: "peer", type: "peer"), ["a": []]) == [.sshNeedsGroups])
        #expect(problems(.groups(["a"]), [:], "tcp").isEmpty)
        // Also with full access.
        #expect(Self.new { ($0.protocolName, $0.source) = ("netbird-ssh", .resource(id: "peer", type: "peer")) }.problems == [.sshNeedsGroups])
    }
}
