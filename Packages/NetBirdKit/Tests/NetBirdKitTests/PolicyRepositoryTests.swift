import Foundation
import NetBirdKit
import Testing

@Suite struct PolicyRepositoryTests {
    private typealias Answer = ScriptedTransport.Answer

    private func repository(_ transport: ScriptedTransport, isReadOnly: Bool = false) throws -> PolicyRepository {
        PolicyRepository(client: APIClient(
            address: try ServerAddress(parsing: "https://netbird.example.com"),
            credential: Credential.token("nbp_test"),
            isReadOnly: isReadOnly,
            transport: transport
        ))
    }

    private static func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private static func list(_ ids: String...) -> Answer {
        .ok("[" + ids.map { #"{"id":"\#($0)","name":"n"}"# }.joined(separator: ",") + "]")
    }

    private static let groups = list("a", "b", "c", "d")
    /// Agreed to once, about something that does not come up again.
    private static let shown = [FieldConflict(field: "name", mine: .string("x"), theirs: .string("y"))]

    private static func ports(_ ranges: ClosedRange<Int>...) -> [PortRange] {
        ranges.map { PortRange(start: $0.lowerBound, end: $0.upperBound) }
    }

    private static func new(_ change: (inout PolicyDraft) -> Void = { _ in }) -> PolicyDraft {
        var draft = PolicyDraft()
        (draft.name, draft.source, draft.destination) = ("web", .groups(["a"]), .groups(["b"]))
        change(&draft)
        return draft
    }

    private func writeFailure<T>(_ body: () async throws(PolicyWriteError) -> T) async -> PolicyWriteError? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error
        }
    }

    /// Saves with everything else as the server has it, and gives the rule of the PUT.
    private func savedRule(
        _ start: PolicyText,
        lists: [Answer] = [groups],
        answer: PolicyText,
        _ change: (inout PolicyDraft) -> Void
    ) async throws -> JSONValue? {
        var draft = try start.draft
        change(&draft)
        let transport = ScriptedTransport(lists + [.ok(start.text), .ok(answer.text)])
        let outcome = try await repository(transport).save(start.policy, draft: draft, overwriting: [])
        guard case .saved = outcome else { Issue.record("\(outcome)"); return nil }
        guard case .array(let rules) = await transport.bodies.first?["rules"] else { return nil }
        #expect(rules.count == 1)
        return rules.first
    }

    // MARK: - Reading

    @Test func readsPoliciesAndChecks() async throws {
        let transport = ScriptedTransport([.ok("[\(PolicyText().text),5]"), .ok(PolicyText().text), Self.list("c1"), .ok(#"{"id":"p2"}"#)])
        let policies = try repository(transport)
        let list = try await policies.policies()
        #expect(list.items.map(\.id) == ["p1"])
        #expect(list.skipped == 1)
        #expect(try await policies.policy(id: "p1").name == "web")
        #expect(try await policies.postureChecks().items.map(\.name) == ["n"])
        #expect(await failure { () throws(APIError) in try await policies.policy(id: "p1") } == .unexpectedResponse)
        #expect(await transport.log == [
            "GET /api/policies", "GET /api/policies/p1", "GET /api/posture-checks", "GET /api/policies/p1",
        ])
    }

    // MARK: - Several rules

    @Test func severalRulesAreNeverWritten() async throws {
        let one = PolicyText()
        // The later rule lost its source in the answer.
        let several = one.with { $0.rules = "[\($0.rule),\($0.with { $0.sources = "null" }.rule)]" }
        #expect(PolicyDraft(try several.policy) == nil)
        var draft = try one.draft
        draft.name = "new"

        // Known before, and come meanwhile.
        for (original, answers, log) in [
            (several, [], []),
            (one, [Self.groups, .ok(several.text)], ["GET /api/groups", "GET /api/policies/p1"]),
        ] as [(PolicyText, [Answer], [String])] {
            for shown in [Self.shown, []] {
                let transport = ScriptedTransport(answers)
                let policies = try repository(transport)
                let policy = try original.policy
                #expect(await writeFailure { () throws(PolicyWriteError) in
                    try await policies.save(policy, draft: draft, overwriting: shown)
                } == .notRepresentable)
                #expect(await transport.log == log)
            }
        }
        for original in [one, several] {
            let transport = ScriptedTransport([.ok(several.text)])
            let policies = try repository(transport)
            let policy = try original.policy
            #expect(await writeFailure { () throws(PolicyWriteError) in try await policies.setEnabled(policy, to: false) } == .notRepresentable)
            #expect(await transport.log == ["GET /api/policies/p1"])
        }
    }

    // MARK: - SSH access

    @Test func limitedNeverBecomesFull() async throws {
        let transport = ScriptedTransport([])
        let policies = try repository(transport)
        let original = try PolicyText.ssh.policy
        var draft = try PolicyText.ssh.draft
        draft.ssh = .limited([:])
        #expect(await writeFailure { () throws(PolicyWriteError) in
            try await policies.save(original, draft: draft, overwriting: Self.shown)
        } == .problems([.noSSHGroup]))
        #expect(await writeFailure { () throws(PolicyWriteError) in
            try await policies.create(Self.new { ($0.protocolName, $0.ssh) = ("netbird-ssh", .limited([:])) })
        } == .problems([.noSSHGroup]))
        #expect(await transport.log == [])

        let rule = try await savedRule(.ssh, answer: PolicyText.ssh.with {
            ($0.sources, $0.users) = (PolicyText.groups("a", "c"), #"{"a":["root"],"c":[]}"#)
        }) { ($0.source, $0.ssh) = (.groups(["a", "c"]), .limited(["a": ["root"], "c": []])) }
        #expect(try rule?["authorized_groups"] == Self.json(#"{"a":["root"],"c":[]}"#))
        #expect(try rule?["sources"] == Self.json(#"["a","c"]"#))
    }

    @Test func fullAccessSendsNoGroups() async throws {
        let rule = try await savedRule(.ssh, answer: PolicyText.ssh.with { $0.users = nil }) { $0.ssh = .full }
        #expect(rule != nil)
        #expect(rule?["authorized_groups"] == nil)
    }

    @Test func aGroupLeavingTheSourcesLeavesSSH() async throws {
        let both = PolicyText.ssh.with {
            ($0.sources, $0.users) = (PolicyText.groups("a", "c"), #"{"a":["root"],"c":[]}"#)
        }
        let rule = try await savedRule(both, answer: .ssh) { $0.source = .groups(["a"]) }
        #expect(try rule?["authorized_groups"] == Self.json(#"{"a":["root"]}"#))
        #expect(try rule?["sources"] == Self.json(#"["a"]"#))

        let transport = ScriptedTransport([])
        let policies = try repository(transport)
        let original = try PolicyText.ssh.policy
        var draft = try PolicyText.ssh.draft
        draft.source = .groups(["c"])
        #expect(draft.problems == [.noSSHGroup])
        #expect(await writeFailure { () throws(PolicyWriteError) in
            try await policies.save(original, draft: draft, overwriting: Self.shown)
        } == .problems([.noSSHGroup]))
        #expect(await transport.log == [])
    }

    @Test func aNewSourceNeedsItsSSHUsers() async throws {
        let transport = ScriptedTransport([])
        let policies = try repository(transport)
        let original = try PolicyText.ssh.policy
        var draft = try PolicyText.ssh.draft
        draft.source = .groups(["a", "c"])
        #expect(draft.problems == [.noSSHGroup])
        #expect(await writeFailure { () throws(PolicyWriteError) in
            try await policies.save(original, draft: draft, overwriting: [])
        } == .problems([.noSSHGroup]))
        #expect(await transport.log == [])
    }

    @Test func leavingSSHDropsItsGroups() async throws {
        let rule = try await savedRule(.ssh, answer: PolicyText().with { $0.ports = #"["22"]"# }) { $0.protocolName = "tcp" }
        #expect(rule?["protocol"] == .string("tcp"))
        #expect(rule?["authorized_groups"] == nil)
        #expect(try rule?["ports"] == Self.json(#"["22"]"#))
    }

    /// What the policy had before would be open next to SSH.
    @Test func becomingSSHSendsPort22() async throws {
        let rule = try await savedRule(PolicyText().with { $0.ports = #"["80","443"]"# }, answer: .ssh) {
            ($0.protocolName, $0.ssh) = ("netbird-ssh", .limited(["a": ["root"]]))
        }
        #expect(try rule?["ports"] == Self.json(#"["22"]"#))
        #expect(try rule?["authorized_groups"] == Self.json(#"{"a":["root"]}"#))
    }

    /// The server takes other ports for SSH and also none.
    @Test func portsOfAnSSHPolicyStay() async throws {
        for ports in [#"["2222","80"]"#, nil] {
            let start = PolicyText.ssh.with { $0.ports = ports }
            let rule = try await savedRule(start, answer: start.with { $0.name = "new" }) { $0.name = "new" }
            #expect(try rule?["ports"] == ports.map(Self.json))
        }
        let rule = try await savedRule(.ssh, answer: PolicyText.ssh.with { $0.ports = #"["2222"]"# }) { $0.ports = Self.ports(2222...2222) }
        #expect(try rule?["ports"] == Self.json(#"["2222"]"#))
    }

    // MARK: - References

    /// The server drops what it does not know, says 200 and leaves the rule on.
    @Test func aDeletedGroupStopsTheSave() async throws {
        let transport = ScriptedTransport([Self.list("a", "b"), .ok(PolicyText().text)])
        let policies = try repository(transport)
        let original = try PolicyText().policy
        var draft = try PolicyText().draft
        draft.destination = .groups(["b", "gone"])
        #expect(await writeFailure { () throws(PolicyWriteError) in
            try await policies.save(original, draft: draft, overwriting: Self.shown)
        } == .missing(.groups(["gone"])))
        #expect(await transport.log == ["GET /api/groups", "GET /api/policies/p1"])

        let other = ScriptedTransport([Self.list("a", "b")])
        let creating = try repository(other)
        #expect(await writeFailure { () throws(PolicyWriteError) in
            try await creating.create(Self.new { $0.source = .groups(["a", "gone"]) })
        } == .missing(.groups(["gone"])))
        #expect(await other.log == ["GET /api/groups"])
    }

    /// Without it the policy would be open. Also when it is the policy's own, or its entry cannot be read.
    @Test(arguments: [list("c2"), .ok(#"[{"id":"c2"},{"name":"c1"}]"#), .ok("[]")] as [ScriptedTransport.Answer])
    func aMissingPostureCheckStopsTheSave(_ checks: ScriptedTransport.Answer) async throws {
        for had in ["null", #"["c1"]"#] {
            let start = PolicyText().with { $0.checks = had }
            let transport = ScriptedTransport([Self.groups, checks, .ok(start.text)])
            let policies = try repository(transport)
            let original = try start.policy
            var draft = try start.draft
            (draft.name, draft.postureCheckIDs) = ("new", ["c1"])
            #expect(await writeFailure { () throws(PolicyWriteError) in
                try await policies.save(original, draft: draft, overwriting: [])
            } == .missing(.postureChecks(["c1"])))
            #expect(await transport.log == ["GET /api/groups", "GET /api/posture-checks", "GET /api/policies/p1"])
        }
        let creating = try repository(ScriptedTransport([Self.groups, checks]))
        #expect(await writeFailure { () throws(PolicyWriteError) in
            try await creating.create(Self.new { $0.postureCheckIDs = ["c1"] })
        } == .missing(.postureChecks(["c1"])))
    }

    @Test func aGroupThatCannotBeReadCountsAsMissing() async throws {
        let creating = try repository(ScriptedTransport([.ok(#"[{"id":"a"},{"name":"b"}]"#)]))
        #expect(await writeFailure { () throws(PolicyWriteError) in try await creating.create(Self.new()) } == .missing(.groups(["b"])))
    }

    /// Only a refusal says that the user may not see them. Everything else stops.
    @Test(arguments: [.status(500), .ok("{}"), .failure(.timedOut)] as [ScriptedTransport.Answer])
    func aListThatDoesNotComeStopsTheSave(_ answer: ScriptedTransport.Answer) async throws {
        let original = try PolicyText().policy
        var draft = try PolicyText().draft
        draft.name = "new"
        for lists in [[answer], [Self.groups, answer]] {
            draft.postureCheckIDs = lists.count == 2 ? ["c1"] : []
            let transport = ScriptedTransport(lists)
            let policies = try repository(transport)
            let error = await writeFailure { () throws(PolicyWriteError) in
                try await policies.save(original, draft: draft, overwriting: [])
            }
            guard case .api = error else { Issue.record("\(String(describing: error))"); return }
            #expect(await transport.log.allSatisfy { $0.hasPrefix("GET") })
        }
    }

    @Test func withoutTheRightToReadOnlyOldReferencesGo() async throws {
        let start = PolicyText().with { $0.checks = #"["c1"]"# }
        let forbidden = [Answer.status(403), .status(403)]
        let rule = try await savedRule(start, lists: forbidden, answer: start.with { $0.ports = #"["80"]"# }) { $0.ports = Self.ports(80...80) }
        #expect(try rule?["sources"] == Self.json(#"["a"]"#))

        let original = try start.policy
        for (change, missing) in [
            ({ $0.source = .groups(["a", "c"]) }, .groups(["c"])), ({ $0.postureCheckIDs = ["c1", "c2"] }, .postureChecks(["c2"])),
        ] as [((inout PolicyDraft) -> Void, MissingReference)] {
            var draft = try start.draft
            change(&draft)
            let transport = ScriptedTransport(forbidden + [.ok(start.text)])
            let policies = try repository(transport)
            #expect(await writeFailure { () throws(PolicyWriteError) in
                try await policies.save(original, draft: draft, overwriting: [])
            } == .missing(missing))
            #expect(await transport.requests.count == 3)
        }
        let creating = try repository(ScriptedTransport([.status(403)]))
        #expect(await writeFailure { () throws(PolicyWriteError) in try await creating.create(Self.new()) } == .missing(.groups(["a", "b"])))
    }

    /// Two resources and no checks, so there is nothing to look up.
    @Test func resourcesAskForNoLists() async throws {
        let start = PolicyText().with {
            ($0.sources, $0.sourceResource) = ("null", #"{"id":"p","type":"peer"}"#)
            ($0.destinations, $0.destinationResource) = ("null", #"{"id":"r","type":"host","x_type":1}"#)
        }
        let rule = try await savedRule(start, lists: [], answer: start.with { $0.name = "new" }) { $0.name = "new" }
        #expect(try rule?["sourceResource"] == Self.json(#"{"id":"p","type":"peer"}"#))
        #expect(try rule?["destinationResource"] == Self.json(#"{"id":"r","type":"host","x_type":1}"#))
        // The server refuses a list next to a resource, also an empty one.
        #expect(rule?["sources"] == nil)
        #expect(rule?["destinations"] == nil)
    }

    /// The server takes any ID here and says nothing.
    @Test func aDeletedPeerStopsTheSave() async throws {
        let start = PolicyText()
        var draft = try start.draft
        draft.destination = .resource(id: "gone", type: "peer")
        for (peers, isReadable) in [(Self.list("p"), true), (.status(403), false)] {
            let transport = ScriptedTransport([Self.groups, peers, .ok(start.text)])
            let policies = try repository(transport), original = try start.policy
            #expect(await writeFailure { () throws(PolicyWriteError) in
                try await policies.save(original, draft: draft, overwriting: [])
            } == .missing(.peers(["gone"])), "\(isReadable)")
            #expect(await transport.log == ["GET /api/groups", "GET /api/peers", "GET /api/policies/p1"])
        }
        let creating = try repository(ScriptedTransport([Self.groups, Self.list("p")]))
        #expect(await writeFailure { () throws(PolicyWriteError) in
            try await creating.create(Self.new { $0.destination = .resource(id: "gone", type: "peer") })
        } == .missing(.peers(["gone"])))
    }

    /// Somebody else took the peer out, and the user wants it back after the conflict.
    @Test func aPeerFromBeforeAConflictIsLookedUp() async throws {
        let start = PolicyText().with { ($0.sources, $0.sourceResource) = ("null", #"{"id":"p","type":"peer"}"#) }
        var draft = try start.draft
        draft.ports = Self.ports(443...443)
        let transport = ScriptedTransport([Self.groups, Self.list("p"), .ok(PolicyText().text)])
        let policies = try repository(transport), original = try start.policy
        _ = await writeFailure { () throws(PolicyWriteError) in try await policies.save(original, draft: draft, overwriting: Self.shown) }
        #expect(await transport.log.prefix(3) == ["GET /api/groups", "GET /api/peers", "GET /api/policies/p1"])
    }

    @Test func aSideIsEitherGroupsOrAResource() async throws {
        let resource = PolicyText().with { ($0.sources, $0.sourceResource) = ("null", #"{"id":"p","type":"peer"}"#) }
        let toResource = try await savedRule(PolicyText(), lists: [Self.groups, Self.list("p")], answer: resource) { $0.source = .resource(id: "p", type: "peer") }
        #expect(try toResource?["sourceResource"] == Self.json(#"{"id":"p","type":"peer"}"#))
        #expect(toResource?["sources"] == nil)
        let toGroups = try await savedRule(resource, answer: PolicyText()) { $0.source = .groups(["a"]) }
        #expect(try toGroups?["sources"] == Self.json(#"["a"]"#))
        #expect(toGroups?["sourceResource"] == nil)
    }

    // MARK: - What is sent

    @Test func theRuleFollowsThePolicy() async throws {
        let start = PolicyText().with { ($0.ruleName, $0.ruleDescription) = ("rule", "") }
        var draft = try start.draft
        (draft.name, draft.description, draft.isEnabled) = ("new", "other", false)
        let transport = ScriptedTransport([
            Self.groups, .ok(start.text), .ok(PolicyText().with { ($0.name, $0.description, $0.enabled) = ("new", "other", "false") }.text),
        ])
        let outcome = try await repository(transport).save(start.policy, draft: draft, overwriting: [])
        guard case .saved(let saved) = outcome else { Issue.record("\(outcome)"); return }
        #expect(saved.name == "new")
        #expect(await transport.log == ["GET /api/groups", "GET /api/policies/p1", "PUT /api/policies/p1"])
        #expect(await transport.bodies == [try Self.json(#"""
        {"name":"new","description":"other","enabled":false,"source_posture_checks":null,"x_future":7,"rules":[
         {"id":"p1","name":"new","description":"other","enabled":false,"action":"accept","bidirectional":true,
          "protocol":"tcp","sources":["a"],"destinations":["b"],"x_rule":8}]}
        """#)])
    }

    /// Another name must not switch the rule on.
    @Test func aRuleThatIsOffStaysOff() async throws {
        let start = PolicyText().with { $0.ruleEnabled = "false" }
        let rule = try await savedRule(start, answer: start.with { ($0.name, $0.enabled) = ("new", "false") }) { $0.name = "new" }
        #expect(rule?["enabled"] == .bool(false))
    }

    @Test func unknownFieldsStay() async throws {
        let start = PolicyText().with { ($0.proto, $0.action, $0.ports) = ("tcp", "log", #"["80"]"#) }
        let transport = ScriptedTransport([Self.groups, .ok(start.text), .ok(start.with { $0.bidirectional = "false" }.text)])
        var draft = try start.draft
        draft.isBidirectional = false
        let outcome = try await repository(transport).save(start.policy, draft: draft, overwriting: [])
        guard case .saved = outcome else { Issue.record("\(outcome)"); return }
        #expect(await transport.bodies == [try Self.json(#"""
        {"name":"web","description":"text","enabled":true,"source_posture_checks":null,"x_future":7,"rules":[
         {"id":"p1","name":"web","description":"text","enabled":true,"action":"log","bidirectional":false,"ports":["80"],
          "protocol":"tcp","sources":["a"],"destinations":["b"],"x_rule":8}]}
        """#)])
    }

    @Test func portsAndRangesAreNeverMixed() async throws {
        let ranges = #"[{"start":80,"end":80},{"start":443,"end":443},{"start":1000,"end":2000}]"#
        let single = PolicyText().with { $0.ports = #"["80","443"]"# }, mixed = PolicyText().with { $0.ranges = ranges }
        let toRanges = try await savedRule(single, answer: mixed) { $0.ports.append(PortRange(start: 1000, end: 2000)) }
        #expect(try toRanges?["port_ranges"] == Self.json(ranges))
        #expect(toRanges?["ports"] == nil)

        let toPorts = try await savedRule(mixed, answer: single) { $0.ports.removeLast() }
        #expect(try toPorts?["ports"] == Self.json(#"["80","443"]"#))
        #expect(toPorts?["port_ranges"] == nil)

        let transport = ScriptedTransport([Self.groups, .ok(mixed.text)])
        _ = try await repository(transport).create(Self.new { ($0.protocolName, $0.ports) = ("tcp", Self.ports(443...443, 1000...2000, 80...80)) })
        guard case .array(let rules) = await transport.bodies.first?["rules"] else { Issue.record("No rules"); return }
        #expect(try rules.first?["port_ranges"] == Self.json(ranges))
        #expect(rules.first?["ports"] == nil)
    }

    @Test func aBackwardsRangeIsNotSent() async throws {
        let policies = try repository(ScriptedTransport([]))
        for (ports, problem) in [
            ([PortRange(start: 90, end: 80)], .badRange), ([PortRange(start: 70_000, end: 70_000)], .badPort),
        ] as [([PortRange], PolicyDraft.Problem)] {
            #expect(await writeFailure { () throws(PolicyWriteError) in
                try await policies.create(Self.new { ($0.protocolName, $0.ports) = ("tcp", ports) })
            } == .problems([problem]))
        }
    }

    @Test(arguments: ["all", "icmp"])
    func allAndICMPSendNoPorts(_ proto: String) async throws {
        let start = PolicyText().with { $0.ports = #"["80"]"# }
        let rule = try await savedRule(start, answer: PolicyText().with { $0.proto = proto }) { $0.protocolName = proto }
        #expect(rule?["protocol"] == .string(proto))
        #expect(rule?["ports"] == nil)
        #expect(rule?["port_ranges"] == nil)

        let transport = ScriptedTransport([Self.groups, .ok(PolicyText().with { ($0.proto, $0.description, $0.bidirectional) = (proto, "", "false") }.text)])
        let outcome = try await repository(transport).create(Self.new {
            ($0.protocolName, $0.ports, $0.isBidirectional) = (proto, Self.ports(80...90), false)
        })
        guard case .created = outcome else { Issue.record("\(outcome)"); return }
        #expect(await transport.bodies == [try Self.json(#"""
        {"name":"web","description":"","enabled":true,"source_posture_checks":[],"rules":[
         {"name":"web","description":"","enabled":true,"action":"accept","bidirectional":false,"protocol":"\#(proto)",
          "sources":["a"],"destinations":["b"]}]}
        """#)])
    }

    @Test func aNewSSHPolicySendsPort22() async throws {
        let transport = ScriptedTransport([Self.groups, Self.list("c1"), .ok(PolicyText.ssh.with { ($0.description, $0.checks) = ("", #"["c1"]"#) }.text)])
        let outcome = try await repository(transport).create(Self.new {
            ($0.protocolName, $0.ssh, $0.postureCheckIDs) = ("netbird-ssh", .limited(["a": ["root", "root"], "left": []]), ["c1"])
            $0.ports = Self.ports(80...80)
        })
        guard case .created = outcome else { Issue.record("\(outcome)"); return }
        #expect(await transport.log == ["GET /api/groups", "GET /api/posture-checks", "POST /api/policies"])
        #expect(await transport.bodies == [try Self.json(#"""
        {"name":"web","description":"","enabled":true,"source_posture_checks":["c1"],"rules":[
         {"name":"web","description":"","enabled":true,"action":"accept","bidirectional":true,"protocol":"netbird-ssh",
          "ports":["22"],"authorized_groups":{"a":["root"]},"sources":["a"],"destinations":["b"]}]}
        """#)])
    }

    /// Also one that came back without its posture check or with another group.
    @Test(arguments: [
        .failure(.timedOut), .status(500), .status(502), .ok("{}"), .ok(PolicyText().text),
        .ok(PolicyText().with { ($0.description, $0.checks, $0.sources) = ("", #"["c1"]"#, "null") }.text),
    ] as [ScriptedTransport.Answer])
    func aNewPolicyThatIsNotAsAskedIsUnknown(_ answer: ScriptedTransport.Answer) async throws {
        let transport = ScriptedTransport([Self.groups, Self.list("c1"), answer])
        let outcome = try await repository(transport).create(Self.new { ($0.protocolName, $0.postureCheckIDs) = ("tcp", ["c1"]) })
        guard case .outcomeUnknown = outcome else { Issue.record("\(outcome)"); return }
        #expect(await transport.requests.count == 3)
    }

    @Test func whatIsAlreadySoSendsNoPUT() async throws {
        let start = PolicyText().with { ($0.ports, $0.checks, $0.sources) = (#"["443","80"]"#, #"["c1","c2"]"#, PolicyText.groups("c", "a")) }
        var draft = try start.draft
        draft.ports.reverse()
        // The second time somebody else has made the same change.
        for (now, change) in [(start, { _ in }), (start.with { $0.name = "new" }, { $0.name = "new" })] as [(PolicyText, (inout PolicyDraft) -> Void)] {
            change(&draft)
            let transport = ScriptedTransport([Self.groups, Self.list("c1", "c2"), .ok(now.text)])
            let outcome = try await repository(transport).save(start.policy, draft: draft, overwriting: [])
            guard case .saved = outcome else { Issue.record("\(outcome)"); return }
            #expect(await transport.bodies.isEmpty)
        }
    }

    // MARK: - Changed by both

    private func conflicts(
        _ start: PolicyText, now: PolicyText, _ change: (inout PolicyDraft) -> Void
    ) async throws -> [FieldConflict]? {
        var draft = try start.draft
        change(&draft)
        let transport = ScriptedTransport([Self.groups, .ok(now.text)])
        let outcome = try await repository(transport).save(start.policy, draft: draft, overwriting: [])
        #expect(await transport.bodies.isEmpty)
        guard case .conflict(let conflicts) = outcome else { Issue.record("\(outcome)"); return nil }
        return conflicts
    }

    /// The rule of a save after the user saw the conflicts and kept the own version.
    private func overwritten(
        _ start: PolicyText, now: PolicyText, _ change: (inout PolicyDraft) -> Void
    ) async throws -> JSONValue? {
        var draft = try start.draft
        change(&draft)
        let shown = try #require(await conflicts(start, now: now, change))
        // The outcome does not matter, only what is sent.
        let transport = ScriptedTransport([Self.groups, .ok(now.text), .status(422)])
        _ = try await repository(transport).save(start.policy, draft: draft, overwriting: shown)
        guard case .array(let rules) = await transport.bodies.first?["rules"] else { return nil }
        return rules.first
    }

    @Test func aSourceChangedByBothIsAConflict() async throws {
        let now = PolicyText().with { ($0.sources, $0.description) = (PolicyText.groups("a", "d"), "theirs") }
        let change: (inout PolicyDraft) -> Void = { $0.source = .groups(["c", "a"]) }
        #expect(try await conflicts(PolicyText(), now: now, change) == [
            FieldConflict(field: "sources", mine: Self.json(#"["a","c"]"#), theirs: Self.json(#"["a","d"]"#)),
        ])
        let rule = try await overwritten(PolicyText(), now: now, change)
        #expect(try rule?["sources"] == Self.json(#"["a","c"]"#))
        #expect(rule?["description"] == .string("theirs"))

        let resource = PolicyText().with { ($0.sources, $0.sourceResource) = ("null", #"{"id":"p","type":"peer"}"#) }
        #expect(try await conflicts(PolicyText(), now: resource, change) == [
            FieldConflict(field: "sources", mine: Self.json(#"["a","c"]"#), theirs: Self.json(#"{"id":"p","type":"peer"}"#)),
        ])
    }

    @Test func otherChangesOfOthersStay() async throws {
        let start = PolicyText().with { $0.ports = #"["80"]"# }
        let now = start.with { $0.description = "theirs" }
        var draft = try start.draft
        draft.ports = Self.ports(443...443)
        let transport = ScriptedTransport([Self.groups, .ok(now.text), .ok(now.with { $0.ports = #"["443"]"# }.text)])
        let outcome = try await repository(transport).save(start.policy, draft: draft, overwriting: [])
        guard case .saved = outcome else { Issue.record("\(outcome)"); return }
        #expect(await transport.bodies == [try Self.json(#"""
        {"name":"web","description":"theirs","enabled":true,"source_posture_checks":null,"x_future":7,"rules":[
         {"id":"p1","name":"web","description":"theirs","enabled":true,"action":"accept","bidirectional":true,
          "protocol":"tcp","ports":["443"],"sources":["a"],"destinations":["b"],"x_rule":8}]}
        """#)])
    }

    private static func addSource(_ draft: inout PolicyDraft) { draft.source = .groups(["a", "c"]) }

    /// My new source would reach their new destination, which neither of us saw.
    @Test func aSourceHereAndADestinationThereAsk() async throws {
        let now = PolicyText().with { $0.destinations = PolicyText.groups("b", "d") }
        #expect(try await conflicts(PolicyText(), now: now, Self.addSource) == [
            FieldConflict(field: "destinations", mine: Self.json(#"["b"]"#), theirs: Self.json(#"["b","d"]"#)),
        ])
        let rule = try await overwritten(PolicyText(), now: now, Self.addSource)
        #expect(try rule?["sources"] == Self.json(#"["a","c"]"#))
        #expect(try rule?["destinations"] == Self.json(#"["b"]"#))
    }

    @Test func aPortHereAndASourceThereAsk() async throws {
        let start = PolicyText().with { $0.ports = #"["80"]"# }
        #expect(try await conflicts(start, now: start.with { $0.sources = PolicyText.groups("a", "d") }) { $0.ports = Self.ports(80...80, 443...443) } == [
            FieldConflict(field: "sources", mine: Self.json(#"["a"]"#), theirs: Self.json(#"["a","d"]"#)),
        ])
    }

    /// Simple on purpose, less access on both sides asks too.
    @Test func narrowingOnBothSidesAsks() async throws {
        let start = PolicyText().with { $0.sources = PolicyText.groups("a", "c") }
        #expect(try await conflicts(start, now: start.with { $0.bidirectional = "false" }) { $0.source = .groups(["a"]) }?.map(\.field) == ["bidirectional"])
    }

    @Test func enablingADropRuleThatNowAcceptsAsks() async throws {
        let start = PolicyText().with { ($0.enabled, $0.action) = ("false", "drop") }
        #expect(try await conflicts(start, now: start.with { $0.action = "accept" }) { $0.isEnabled = true } == [
            FieldConflict(field: "action", mine: .string("drop"), theirs: .string("accept")),
        ])
    }

    @Test func removingACheckFromAPolicyThatIsNowOnAsks() async throws {
        let start = PolicyText().with { ($0.enabled, $0.checks) = ("false", #"["c1"]"#) }
        #expect(try await conflicts(start, now: start.with { $0.enabled = "true" }) { $0.postureCheckIDs = [] } == [
            FieldConflict(field: "enabled", mine: .bool(false), theirs: .bool(true)),
        ])
    }

    /// Also when I changed something else on top.
    @Test func theSameChangeOnBothSidesIsNoConflict() async throws {
        let start = PolicyText().with { ($0.enabled, $0.action) = ("false", "drop") }
        let now = start.with { ($0.enabled, $0.sources) = ("true", PolicyText.groups("a", "c")) }
        for (action, puts) in [("drop", 0), ("accept", 1)] {
            var draft = try start.draft
            (draft.isEnabled, draft.source, draft.action) = (true, .groups(["a", "c"]), action)
            let transport = ScriptedTransport([Self.groups, .ok(now.text)] + (puts == 1 ? [.ok(now.with { $0.action = action }.text)] : []))
            let outcome = try await repository(transport).save(start.policy, draft: draft, overwriting: [])
            guard case .saved = outcome else { Issue.record("\(outcome)"); continue }
            #expect(await transport.bodies.count == puts)
        }
    }

    @Test func aNameHereAndADescriptionThereMerge() async throws {
        let now = PolicyText().with { $0.description = "theirs" }
        var draft = try PolicyText().draft
        draft.name = "mine"
        let transport = ScriptedTransport([Self.groups, .ok(now.text), .ok(now.with { $0.name = "mine" }.text)])
        let outcome = try await repository(transport).save(PolicyText().policy, draft: draft, overwriting: [])
        guard case .saved = outcome else { Issue.record("\(outcome)"); return }
        #expect(await transport.bodies.first?["name"] == .string("mine"))
        #expect(await transport.bodies.first?["description"] == .string("theirs"))
    }

    @Test func anotherChangeOfTheReachAsksAgain() async throws {
        let now = PolicyText().with { $0.destinations = PolicyText.groups("b", "d") }
        let shown = try #require(await conflicts(PolicyText(), now: now, Self.addSource))
        var draft = try PolicyText().draft
        Self.addSource(&draft)
        let transport = ScriptedTransport([Self.groups, .ok(now.with { $0.ports = #"["80"]"# }.text)])
        let outcome = try await repository(transport).save(PolicyText().policy, draft: draft, overwriting: shown)
        guard case .conflict(let conflicts) = outcome else { Issue.record("\(outcome)"); return }
        #expect(conflicts.map(\.field) == ["destinations", "ports"])
        #expect(await transport.bodies.isEmpty)
    }

    /// Full access here plus a new source, limited access there. Neither wanted the new source to get in unlimited.
    @Test func aNewSourceMeetsNewLimitsAsAConflict() async throws {
        let full = PolicyText.ssh.with { $0.users = nil }
        let change: (inout PolicyDraft) -> Void = { $0.source = .groups(["a", "c"]) }
        #expect(try await conflicts(full, now: .ssh, change) == [
            FieldConflict(field: "authorized_groups", mine: .null, theirs: Self.json(#"{"a":["root"]}"#)),
        ])
        // Told about it, the user took the own version.
        let rule = try await overwritten(full, now: .ssh, change)
        #expect(try rule?["sources"] == Self.json(#"["a","c"]"#))
        #expect(rule != nil && rule?["authorized_groups"] == nil)
    }

    /// Its users come back only together with the source, and only after a question about both.
    @Test func usersOfASourceThatLeftDoNotComeBackAlone() async throws {
        let both = PolicyText.ssh.with { ($0.sources, $0.users) = (PolicyText.groups("a", "c"), #"{"a":["root"],"c":["root"]}"#) }
        let change: (inout PolicyDraft) -> Void = { $0.ssh = .limited(["a": ["admin"], "c": ["root"]]) }
        #expect(try await conflicts(both, now: .ssh, change)?.map(\.field) == ["authorized_groups", "sources"])
        let rule = try await overwritten(both, now: .ssh, change)
        #expect(try rule?["sources"] == Self.json(#"["a","c"]"#))
        #expect(try rule?["authorized_groups"] == Self.json(#"{"a":["admin"],"c":["root"]}"#))
    }

    /// Ports typed for TCP say something else for SSH.
    @Test func portsOfAnotherProtocolAreAConflict() async throws {
        let start = PolicyText().with { $0.ports = #"["80"]"# }
        let now = start.with { $0.proto = "udp" }
        #expect(try await conflicts(start, now: now) { $0.ports = Self.ports(443...443) } == [
            FieldConflict(field: "protocol", mine: .string("tcp"), theirs: .string("udp")),
        ])
        let rule = try await overwritten(start, now: now) { $0.ports = Self.ports(443...443) }
        #expect(rule?["protocol"] == .string("tcp"))
        #expect(try rule?["ports"] == Self.json(#"["443"]"#))
    }

    /// The user agreed to overwrite a name. The limit on SSH came after that.
    @Test func overwritingCoversOnlyWhatWasShown() async throws {
        let full = PolicyText.ssh.with { $0.users = nil }
        let renamed = full.with { $0.name = "theirs" }
        let change: (inout PolicyDraft) -> Void = { ($0.name, $0.source) = ("mine", .groups(["a", "c"])) }
        let shown = try #require(await conflicts(full, now: renamed, change))
        let name = FieldConflict(field: "name", mine: .string("mine"), theirs: .string("theirs"))
        #expect(shown == [name])

        var draft = try full.draft
        change(&draft)
        for (now, expected) in [
            (renamed.with { $0.users = #"{"a":["root"]}"# },
             [FieldConflict(field: "authorized_groups", mine: .null, theirs: try Self.json(#"{"a":["root"]}"#)), name]),
            // The same field with another value.
            (full.with { $0.name = "third" }, [FieldConflict(field: "name", mine: .string("mine"), theirs: .string("third"))]),
        ] {
            let transport = ScriptedTransport([Self.groups, .ok(now.text)])
            let outcome = try await repository(transport).save(full.policy, draft: draft, overwriting: shown)
            guard case .conflict(let conflicts) = outcome else { Issue.record("\(outcome)"); continue }
            #expect(conflicts == expected)
            #expect(await transport.bodies.isEmpty)
        }
        #expect(try await overwritten(full, now: renamed, change)?["name"] == .string("mine"))
        // Seen, and settled by the other person since. Nothing new to ask.
        let transport = ScriptedTransport([Self.groups, .ok(full.text), .status(422)])
        _ = try await repository(transport).save(full.policy, draft: draft, overwriting: shown)
        #expect(await transport.bodies.count == 1)
    }

    /// Who is reached on one side, what happens to them on the other.
    @Test func reachAndEffectAreAskedAboutTogether() async throws {
        typealias Change = (inout PolicyDraft) -> Void
        let drop = PolicyText().with { $0.action = "drop" }
        let checked = PolicyText().with { $0.checks = #"["c1"]"# }
        let off = PolicyText().with { $0.enabled = "false" }
        let addSource: Change = { $0.source = .groups(["a", "c"]) }
        let addDestination: Change = { $0.destination = .groups(["b", "c"]) }
        let wider = #"["a","c"]"#
        for (start, now, change, field, mine, theirs) in [
            (drop, PolicyText(), addSource, "action", #""drop""#, #""accept""#),
            (drop, PolicyText(), addDestination, "action", #""drop""#, #""accept""#),
            (off, PolicyText(), addSource, "enabled", "false", "true"),
            (off, PolicyText(), { $0.isBidirectional = false }, "enabled", "false", "true"),
            (off, PolicyText(), { $0.protocolName = "udp" }, "enabled", "false", "true"),
            (off, PolicyText(), { $0.ports = Self.ports(80...80) }, "enabled", "false", "true"),
            // The other way round.
            (drop, drop.with { $0.sources = PolicyText.groups("a", "c") }, { $0.action = "accept" }, "sources", #"["a"]"#, wider),
            (off, off.with { $0.sources = PolicyText.groups("a", "c") }, { $0.isEnabled = true }, "sources", #"["a"]"#, wider),
            (checked, checked.with { $0.bidirectional = "false" }, { $0.postureCheckIDs = [] }, "bidirectional", "true", "false"),
        ] as [(PolicyText, PolicyText, Change, String, String, String)] {
            #expect(try await conflicts(start, now: now, change) == [
                FieldConflict(field: field, mine: Self.json(mine), theirs: Self.json(theirs)),
            ])
        }

        var draft = try checked.draft
        addSource(&draft)
        let transport = ScriptedTransport([Self.groups, Self.list("c1"), .ok(PolicyText().text)])
        let outcome = try await repository(transport).save(checked.policy, draft: draft, overwriting: [])
        guard case .conflict(let conflicts) = outcome else { Issue.record("\(outcome)"); return }
        #expect(try conflicts == [FieldConflict(field: "source_posture_checks", mine: Self.json(#"["c1"]"#), theirs: .array([]))])
        #expect(await transport.bodies.isEmpty)

        // The own version is the whole of it: still off, with the new source.
        let rule = try await overwritten(off, now: PolicyText(), addSource)
        #expect(rule?["enabled"] == .bool(false))
        #expect(try rule?["sources"] == Self.json(wider))
    }

    @Test func aNameNeverAsksAboutTheRest() async throws {
        let now = PolicyText().with { ($0.enabled, $0.action, $0.sources) = ("false", "drop", PolicyText.groups("a", "c")) }
        var draft = try PolicyText().draft
        draft.name = "new"
        let transport = ScriptedTransport([Self.groups, .ok(now.text), .ok(now.with { $0.name = "new" }.text)])
        let outcome = try await repository(transport).save(PolicyText().policy, draft: draft, overwriting: [])
        guard case .saved = outcome else { Issue.record("\(outcome)"); return }
    }

    // MARK: - Hidden limits

    @Test func temporaryAccessIsNeverWritten() async throws {
        let original = try PolicyText.temporary.policy
        for isOn in [true, false] {
            let policies = try repository(ScriptedTransport([.ok(PolicyText.temporary.text)]))
            #expect(await writeFailure { () throws(PolicyWriteError) in try await policies.setEnabled(original, to: isOn) } == .notRepresentable)
        }
        let policies = try repository(ScriptedTransport([]))
        #expect(await writeFailure { () throws(PolicyWriteError) in
            try await policies.save(original, draft: Self.new(), overwriting: [])
        } == .notRepresentable)
    }

    // MARK: - Lost and refused

    @Test func aLostSaveLooksAgain() async throws {
        let done = PolicyText().with { $0.name = "new" }
        var draft = try PolicyText().draft
        draft.name = "new"
        for answer in [.failure(.timedOut), .status(502), .ok("{}"), .ok(PolicyText().text)] as [Answer] {
            let transport = ScriptedTransport([Self.groups, .ok(PolicyText().text), answer, .ok(done.text)])
            let outcome = try await repository(transport).save(PolicyText().policy, draft: draft, overwriting: [])
            guard case .outcomeUnknown(let current) = outcome else { Issue.record("\(outcome)"); return }
            #expect(current?.name == "new")
            #expect(await transport.requests.count == 4)
        }
        let refused = ScriptedTransport([Self.groups, .ok(PolicyText().text), .status(422)])
        let outcome = try await repository(refused).save(PolicyText().policy, draft: draft, overwriting: [])
        guard case .refused(.rejected(message: "")) = outcome else { Issue.record("\(outcome)"); return }
    }

    /// Deleted between the look and the change. The policy is open then, so nobody may call that saved.
    @Test func aPostureCheckTheServerDroppedIsNotSaved() async throws {
        let start = PolicyText().with { $0.checks = #"["c1"]"# }
        let open = start.with { ($0.name, $0.checks) = ("new", "[]") }
        var draft = try start.draft
        draft.name = "new"
        let transport = ScriptedTransport([Self.groups, Self.list("c1"), .ok(start.text), .ok(open.text), .ok(open.text)])
        let outcome = try await repository(transport).save(start.policy, draft: draft, overwriting: [])
        guard case .outcomeUnknown(let current) = outcome else { Issue.record("\(outcome)"); return }
        #expect(current?.postureCheckIDs == [])
    }

    // MARK: - Switching

    @Test func switchingOnlySwitches() async throws {
        // Somebody else changed nearly everything after the page was opened. The backwards range is theirs too.
        let now = PolicyText().with {
            ($0.name, $0.ruleName, $0.ruleDescription, $0.checks) = ("theirs", "rule", "", #"["c1"]"#)
            ($0.sources, $0.ranges, $0.bidirectional) = (PolicyText.groups("d", "a"), #"[{"start":90,"end":80}]"#, "false")
        }
        let transport = ScriptedTransport([.ok(now.text), .ok(now.with { $0.enabled = "false" }.text)])
        let outcome = try await repository(transport).setEnabled(PolicyText().policy, to: false)
        guard case .saved(let saved) = outcome else { Issue.record("\(outcome)"); return }
        #expect(saved.isEnabled == false)
        #expect(await transport.log == ["GET /api/policies/p1", "PUT /api/policies/p1"])
        #expect(await transport.bodies == [try Self.json(#"""
        {"name":"theirs","description":"text","enabled":false,"source_posture_checks":["c1"],"x_future":7,"rules":[
         {"id":"p1","name":"rule","description":"","enabled":false,"action":"accept","bidirectional":false,
          "protocol":"tcp","sources":["d","a"],"destinations":["b"],"port_ranges":[{"start":90,"end":80}],"x_rule":8}]}
        """#)])
    }

    @Test func whatIsSwitchedAlreadyIsNotWritten() async throws {
        let ruleOff = PolicyText().with { $0.ruleEnabled = "false" }
        for (now, wanted) in [(PolicyText(), true), (PolicyText().with { $0.enabled = "false" }, false), (ruleOff, false)] {
            let transport = ScriptedTransport([.ok(now.text)])
            let outcome = try await repository(transport).setEnabled(PolicyText().policy, to: wanted)
            guard case .saved = outcome else { Issue.record("\(outcome)"); return }
            #expect(await transport.requests.count == 1)
        }
        let transport = ScriptedTransport([.ok(ruleOff.text), .ok(PolicyText().text)])
        guard case .saved = try await repository(transport).setEnabled(ruleOff.policy, to: true) else { Issue.record("Not saved"); return }
        #expect(await transport.bodies.first?["enabled"] == .bool(true))
    }

    @Test func aLostSwitchLooksAgain() async throws {
        let off = PolicyText().with { $0.enabled = "false" }
        // The last answer is off, but lost its source group on the way.
        for answer in [
            .failure(.timedOut), .status(502), .ok("{}"), .ok(PolicyText().text), .ok(off.with { $0.sources = "null" }.text),
        ] as [Answer] {
            let transport = ScriptedTransport([.ok(PolicyText().text), answer, .ok(off.text)])
            let outcome = try await repository(transport).setEnabled(PolicyText().policy, to: false)
            guard case .outcomeUnknown(let current) = outcome else { Issue.record("\(outcome)"); return }
            #expect(current?.isEnabled == false)
            #expect(await transport.log == ["GET /api/policies/p1", "PUT /api/policies/p1", "GET /api/policies/p1"])
        }
    }

    @Test func aServerErrorAfterASwitchIsCheckedBeforeItCounts() async throws {
        func result(_ after: Answer) async throws -> SaveOutcome<Policy> {
            try await repository(ScriptedTransport([.ok(PolicyText().text), .status(500), after])).setEnabled(PolicyText().policy, to: false)
        }
        let done = try await result(.ok(PolicyText().with { $0.enabled = "false" }.text))
        guard case .saved = done else { Issue.record("\(done)"); return }
        let open = try await result(.ok(PolicyText().text))
        guard case .refused(.serverFailure(status: 500)) = open else { Issue.record("\(open)"); return }
        let unclear = try await result(.failure(.timedOut))
        guard case .outcomeUnknown(current: nil) = unclear else { Issue.record("\(unclear)"); return }
    }

    /// The policy is neither as before nor as asked, so nobody knows whether the change was in.
    @Test func aThirdStateAfterAServerErrorIsUnknown() async throws {
        let third = PolicyText().with { $0.sources = PolicyText.groups("d") }
        let several = PolicyText().with { $0.rules = "[\($0.rule),\($0.rule)]" }
        for after in [third, several] {
            let switching = ScriptedTransport([.ok(PolicyText().text), .status(500), .ok(after.text)])
            let switched = try await repository(switching).setEnabled(PolicyText().policy, to: false)
            guard case .outcomeUnknown(let current) = switched else { Issue.record("\(switched)"); continue }
            #expect(try current?.raw == after.policy.raw)

            var draft = try PolicyText().draft
            draft.name = "new"
            let saving = ScriptedTransport([Self.groups, .ok(PolicyText().text), .status(500), .ok(after.text)])
            let saved = try await repository(saving).save(PolicyText().policy, draft: draft, overwriting: [])
            guard case .outcomeUnknown(_?) = saved else { Issue.record("\(saved)"); continue }
        }
    }

    /// Switching off a rule that blocks would let everything through that it blocked.
    @Test func switchingOffAnotherActionAsks() async throws {
        let drop = PolicyText().with { $0.action = "drop" }
        // No draft, and only the first rule counts.
        let several = PolicyText().with { $0.rules = "[\($0.rule),\(drop.rule)]" }
        let unreadable = PolicyText().with { $0.rules = "[\($0.rule.replacing(#""action":"accept""#, with: #""action":5"#))]" }
        for (original, now, mine) in [
            (PolicyText(), drop, .string("accept")), (drop, PolicyText(), .string("drop")), (several, drop, .string("accept")),
            (unreadable, PolicyText(), nil), (PolicyText().with { $0.rules = "null" }, PolicyText(), nil),
        ] as [(PolicyText, PolicyText, JSONValue?)] {
            let transport = ScriptedTransport([.ok(now.text), .ok(now.with { $0.enabled = "false" }.text)])
            let outcome = try await repository(transport).setEnabled(original.policy, to: false)
            guard case .conflict(let conflicts) = outcome else { Issue.record("\(outcome)"); continue }
            #expect(conflicts == [FieldConflict(field: "action", mine: mine, theirs: .string(now.action))])
            #expect(await transport.log == ["GET /api/policies/p1"])
        }

        // The same action, so it is quick.
        for original in [several, PolicyText().with { $0.sources = "null" }] {
            let transport = ScriptedTransport([.ok(PolicyText().text), .ok(PolicyText().with { $0.enabled = "false" }.text)])
            let outcome = try await repository(transport).setEnabled(original.policy, to: false)
            guard case .saved = outcome else { Issue.record("\(outcome)"); continue }
        }
    }

    /// What the user wanted to switch on is not what is there now.
    @Test func switchingOnSomethingElseAsks() async throws {
        let off = PolicyText().with { $0.enabled = "false" }
        for (now, field) in [
            (off.with { $0.sources = PolicyText.groups("a", "c") }, "sources"), (off.with { $0.destinations = PolicyText.groups("c") }, "destinations"),
            (off.with { $0.ports = #"["80"]"# }, "ports"), (off.with { $0.proto = "udp" }, "protocol"),
            (off.with { $0.bidirectional = "false" }, "bidirectional"), (off.with { $0.action = "drop" }, "action"),
            (off.with { $0.checks = #"["c1"]"# }, "source_posture_checks"),
        ] {
            let transport = ScriptedTransport([.ok(now.text)])
            let outcome = try await repository(transport).setEnabled(off.policy, to: true)
            guard case .conflict(let conflicts) = outcome else { Issue.record("\(field) \(outcome)"); continue }
            #expect(conflicts.map(\.field) == [field])
            #expect(await transport.requests.count == 1)
        }
        let limited = PolicyText.ssh.with { $0.enabled = "false" }
        let transport = ScriptedTransport([.ok(limited.with { $0.users = nil }.text)])
        let outcome = try await repository(transport).setEnabled(limited.policy, to: true)
        guard case .conflict(let conflicts) = outcome else { Issue.record("\(outcome)"); return }
        #expect(try conflicts == [FieldConflict(field: "authorized_groups", mine: Self.json(#"{"a":["root"]}"#), theirs: .null)])

        // Another name is no reason, and then the same policy goes on.
        let renamed = off.with { ($0.name, $0.description) = ("theirs", "theirs") }
        let naming = ScriptedTransport([.ok(renamed.text), .ok(renamed.with { $0.enabled = "true" }.text)])
        guard case .saved = try await repository(naming).setEnabled(off.policy, to: true) else { Issue.record("Not saved"); return }
    }

    // MARK: - All of them

    @Test func deletesByID() async throws {
        let transport = ScriptedTransport([.ok("{}")])
        try await repository(transport).delete(id: "p?1")
        #expect(await transport.log == ["DELETE /api/policies/p%3F1"])
    }

    @Test func readOnlyRefusesAllFour() async throws {
        try await expectAllFourFail(repository(ScriptedTransport([]), isReadOnly: true), with: .readOnly)
    }

    @Test func aPolicyChangePastItsDeadlineIsNotSent() async throws {
        try await expectAllFourFail(repository(ScriptedTransport([])).limited(by: WriteDeadline(.now - .seconds(1))), with: .deadlinePassed)
    }

    private func expectAllFourFail(_ policies: PolicyRepository, with error: APIError) async throws {
        let original = try PolicyText().policy
        var draft = try PolicyText().draft
        draft.name = "new"
        #expect(await writeFailure { () throws(PolicyWriteError) in try await policies.create(draft) } == .api(error))
        #expect(await writeFailure { () throws(PolicyWriteError) in try await policies.save(original, draft: draft, overwriting: []) } == .api(error))
        #expect(await writeFailure { () throws(PolicyWriteError) in try await policies.setEnabled(original, to: false) } == .api(error))
        #expect(await failure { () throws(APIError) in try await policies.delete(id: "p1") } == error)
    }
}
