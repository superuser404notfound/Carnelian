import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

@Suite(.timeLimit(.minutes(1)))
struct PolicyEditModelTests {
    private let post = "POST /api/policies", put = "PUT /api/policies/x1", one = "GET /api/policies/x1", list = PolicyScene.list
    private let ssh = PolicyDraft.sshProtocol
    private let nas: Set<String> = ["100.64.0.1"], router: Set<String> = ["100.64.0.2"]
    private let loses = "With these changes, access that this policy gives now can stop working. Other policies may still allow it."
    private let changing = "This is what changes:"
    private let stopped = "Nothing was saved"
    private let staysOff = "This policy is off, so nothing changes for the traffic until someone switches it on."
    private let onceOn = "As soon as the policy is on, this applies:"
    private let allowsOnceOn = "This policy allows access from its sources to its destinations as soon as it is on."

    private func sshText(_ users: String?, from: String = #""sources":[{"id":"g-servers","name":"servers","peers_count":1}]"#, bothWays: Bool = false, ports: String = #"["22"]"#) -> String {
        fullPolicyText(ruleText(from: from, protocolName: ssh, bothWays: bothWays, more: #","ports":\#(ports)\#(users.map { #","authorized_groups":\#($0)"# } ?? "")"#))
    }

    private func form(_ scene: PolicyScene, own: Set<String> = []) async throws -> PolicyEditModel {
        let sheet = PolicyFormSheet(policies: scene.policies, groups: scene.groups, peers: scene.peerStore) { own }
        await sheet.edit("x1", try scene.session)
        let form = try #require(sheet.form)
        kept.sheets.append(sheet)
        return form
    }

    private func newForm(_ scene: PolicyScene) async throws -> (PolicyFormSheet, PolicyEditModel) {
        let sheet = PolicyFormSheet(policies: scene.policies, groups: scene.groups, peers: scene.peerStore) { [] }
        await sheet.startNew(try scene.session)
        let form = try #require(sheet.form)
        form.name = " shop "
        form.toggle(group: "g-servers", .source)
        form.toggle(group: "g-lab", .destination)
        kept.sheets.append(sheet)
        return (sheet, form)
    }

    /// The view holds the sheet, and without it the form counts as gone.
    private final class Kept { var sheets: [PolicyFormSheet] = [] }
    private let kept = Kept()

    private func words(_ form: PolicyEditModel) throws -> [String] { text(try #require(form.question).consequence).components(separatedBy: "\n\n") }
    private func sent(_ scene: PolicyScene, _ line: String) throws -> JSONValue { try json(try #require(scene.server.sent.last { $0.line == line }).body) }
    private func rule(_ scene: PolicyScene, _ line: String) throws -> JSONValue {
        guard case .array(let rules)? = try sent(scene, line)["rules"] else { throw APIError.unexpectedResponse }
        return try #require(rules.first)
    }

    /// Saves and expects a question. Nothing is sent before it is answered.
    private func ask(_ scene: PolicyScene, _ form: PolicyEditModel) async throws -> [String] {
        let before = form.questionCount
        await form.save()
        #expect(scene.writes.isEmpty && form.ending == nil && form.questionCount == before + 1 && !form.hasNotice)
        return try words(form)
    }

    // MARK: The form

    @Test func theFormShowsThePolicy() async throws {
        let scene = try await PolicyScene(fullPolicyText(checks: #"["c1"]"#))
        let form = try await form(scene)
        #expect(form.protocolName == "tcp" && form.portsText == "80, 443" && !form.isBidirectional && form.isEnabled && form.name == "web")
        #expect(form.source.groupIDs == ["g-servers"] && form.destination.groupIDs == ["g-lab"] && form.checkIDs == ["c1"])
        #expect(!form.hasChanges && !form.canSave && form.problems.isEmpty)
        // All can be chosen here.
        #expect(form.groupChoices(.source).map(\.name) == ["All", "lab", "servers"])
        #expect(form.checkChoices.map(\.name) == ["current client"])
        form.portsText = "443"
        #expect(form.hasChanges)
        // The order does not count.
        form.portsText = "443,80"
        #expect(!form.hasChanges)
    }

    @Test func onlyWhoMayGetsAForm() async throws {
        for rights in [#""read":true"#, #""read":true,"create":true"#] {
            let scene = try await PolicyScene(rights: rights), session = try scene.session
            let sheet = PolicyFormSheet(policies: scene.policies, groups: scene.groups, peers: scene.peerStore)
            #expect(!PolicyFormSheet.offersEditing(try policy(), session))
            await sheet.edit("x1", session)
            #expect(sheet.form == nil)
            await sheet.startNew(session)
            #expect((sheet.form != nil) == rights.contains("create"))
        }
        // One that cannot be written has no form, also if it became so just now.
        let scene = try await PolicyScene(), session = try scene.session
        #expect(PolicyFormSheet.offersEditing(try policy(), session))
        #expect(!PolicyFormSheet.offersEditing(try policy(fullPolicyText(ruleText(), ruleText())), session))
        scene.show(fullPolicyText(ruleText(), ruleText()))
        let sheet = PolicyFormSheet(policies: scene.policies, groups: scene.groups, peers: scene.peerStore)
        await sheet.edit("x1", session)
        #expect(sheet.form == nil)
    }

    @Test func emptyPortsAreAllAndSaySo() async throws {
        let scene = try await PolicyScene()
        let (_, form) = try await newForm(scene)
        #expect(!form.showsPorts)
        form.choose(protocol: "tcp")
        #expect(form.showsPorts && form.portsProblem == nil)
        #expect(text(form.portsNote) == "Nothing entered means all ports.")
        form.portsText = "x"
        #expect(form.portsProblem == .unreadable("x") && !form.canSave)
        form.portsText = "80, 1000-2000"
        #expect(form.canSave && text(form.portsNote) == "For example 80, 443, 1000-2000. Nothing entered means all ports.")
        // Hidden text stops nobody.
        form.portsText = "x"
        for name in ["icmp", ssh, "all"] {
            form.choose(protocol: name)
            #expect(!form.showsPorts && form.canSave)
        }
        form.choose(protocol: "udp")
        form.portsText = " "
        scene.server.answer(post, 200, fullPolicyText(id: "x2", name: "shop", ruleText(protocolName: "udp", bothWays: true, more: "")))
        await form.save()
        #expect(form.question == nil)
        #expect(try rule(scene, post)["ports"] == nil && rule(scene, post)["port_ranges"] == nil && rule(scene, post)["protocol"] == .string("udp"))
        #expect(try sent(scene, post)["name"] == .string("shop"))
        guard case .saved("x2")? = form.ending else { Issue.record("not saved"); return }
    }

    @Test func aResourceStays() async throws {
        let exit = #""destinations":null,"destinationResource":{"id":"e1","type":"exit_node"}"#
        let scene = try await PolicyScene(fullPolicyText(ruleText(to: exit)))
        let form = try await form(scene)
        #expect(form.destination.kind == .other && form.kinds(.destination) == [.groups, .peer, .other])
        #expect(form.kinds(.source) == [.groups, .peer])
        form.portsText = "80, 443, 8080"
        let saved = fullPolicyText(ruleText(to: exit, more: #","ports":["80","443","8080"]"#))
        scene.server.answer(put, 200, saved)
        scene.show(saved, after: put)
        await form.save()
        #expect(try rule(scene, put)["destinationResource"] == json(#"{"id":"e1","type":"exit_node"}"#))
        #expect(try rule(scene, put)["destinations"] == nil)
        // It can be left, and taken again.
        form.choose(.groups, .destination)
        #expect(form.problems.contains(.noDestination))
        form.choose(.other, .destination)
        #expect(!form.problems.contains(.noDestination))
    }

    @Test func anActionThatBlocksStaysAndAsks() async throws {
        let scene = try await PolicyScene(fullPolicyText(ruleText(action: "drop")))
        let form = try await form(scene, own: router)
        form.portsText = ""
        let words = try await ask(scene, form)
        #expect(words.first == "This policy blocks traffic. With these changes, access can be lost, and traffic that was blocked can be allowed.")
        #expect(form.question?.selfLockout.map(text) == text(PolicyQuestions.lockout))
        scene.server.answer(put, 200, fullPolicyText(ruleText(action: "drop", more: "")))
        await (try #require(form.question)).perform()
        #expect(try rule(scene, put)["action"] == .string("drop"))
    }

    // MARK: SSH

    @Test func aNewSourceGroupNeedsAChoice() async throws {
        let scene = try await PolicyScene(sshText(#"{"g-servers":["root"]}"#))
        let form = try await form(scene)
        #expect(form.isLimited && form.sshUsers == ["g-servers": .only("root")])
        form.toggle(group: "g-lab", .source)
        #expect(form.problems == [.noSSHGroup] && !form.canSave)
        // Nothing typed is not "any user".
        form.setUsers(.only(" , "), for: "g-lab")
        #expect(form.problems == [.noSSHGroup] && !form.canSave)
        form.setUsers(.only("deploy, web,deploy"), for: "g-lab")
        #expect(form.canSave)
        scene.server.answer(put, 200, sshText(#"{"g-servers":["root"],"g-lab":["deploy","web"]}"#, from: #""sources":[{"id":"g-servers"},{"id":"g-lab"}]"#))
        await form.save()
        #expect(form.question == nil)
        #expect(try rule(scene, put)["authorized_groups"] == json(#"{"g-servers":["root"],"g-lab":["deploy","web"]}"#))
        #expect(try rule(scene, put)["ports"] == json(#"["22"]"#))
    }

    @Test func aSourceThatGoesTakesItsUsersAlong() async throws {
        let scene = try await PolicyScene(sshText(#"{"g-servers":["root"]}"#))
        let form = try await form(scene)
        form.toggle(group: "g-lab", .source)
        form.setUsers(.any, for: "g-lab")
        form.toggle(group: "g-servers", .source)
        #expect(form.sshUsers == ["g-lab": .any] && form.droppedSSH == ["g-servers": "servers"])
        // Back again it needs a new choice.
        form.toggle(group: "g-servers", .source)
        #expect(form.sshUsers == ["g-lab": .any] && form.droppedSSH.isEmpty && form.problems == [.noSSHGroup])
    }

    @Test func limitedWithoutAGroupCannotBeSaved() async throws {
        let scene = try await PolicyScene()
        let (_, form) = try await newForm(scene)
        form.choose(protocol: ssh)
        form.isLimited = true
        #expect(form.problems == [.noSSHGroup] && !form.canSave)
        form.toggle(group: "g-servers", .source)
        #expect(form.problems == [.noSource, .noSSHGroup] && !form.canSave)
        await form.save()
        #expect(scene.writes.isEmpty)
    }

    @Test func switchingToSSHClearsAPeerVisibly() async throws {
        let scene = try await PolicyScene()
        let (_, form) = try await newForm(scene)
        form.choose(.peer, .source)
        form.choose(peer: "p1", .source)
        #expect(form.problems.isEmpty)
        form.choose(protocol: ssh)
        #expect(form.source.kind == .groups && form.source.peerID == nil && form.droppedSource == "nas")
        #expect(form.kinds(.source) == [.groups] && form.kinds(.destination) == [.groups, .peer])
        // The groups from before were not chosen any more when the peer was.
        #expect(form.problems == [.noSource])
        form.toggle(group: "g-servers", .source)
        #expect(form.droppedSource == nil && form.canSave)
    }

    @Test func fullSSHAsks() async throws {
        let full = "The sources can sign in on the destinations as any user."
        let scene = try await PolicyScene(sshText(#"{"g-servers":["root"]}"#, bothWays: true, ports: #"["2222"]"#))
        let form = try await form(scene)
        form.isLimited = false
        let words = try await ask(scene, form)
        #expect(words == [full, changing, "SSH access: Full access", "Sources: servers. This includes: 1 peer.", "Destinations: lab. This includes: 1 peer."])
        #expect(form.question.map { text($0.title) } == "Save the changes to the policy “web”?")
        #expect(form.question.map { text($0.actionTitle) } == "Save changes")
        scene.server.answer(put, 200, sshText(nil, bothWays: true, ports: #"["2222"]"#))
        await (try #require(form.question)).perform()
        #expect(try rule(scene, put)["authorized_groups"] == nil && rule(scene, put)["ports"] == json(#"["2222"]"#))
        guard case .saved("x1")? = form.ending else { Issue.record("not saved"); return }

        // Also a new one.
        let other = try await PolicyScene()
        let (_, new) = try await newForm(other)
        new.choose(protocol: ssh)
        #expect(try await ask(other, new).first == full)
        #expect(new.question.map { text($0.title) } == "Create the policy “shop”?")
        #expect(new.question.map { text($0.actionTitle) } == "Create policy")
        other.server.answer(post, 200, sshText(nil, bothWays: true).replacing("x1", with: "x2").replacing("web", with: "shop"))
        await (try #require(new.question)).perform()
        #expect(try rule(other, post)["ports"] == json(#"["22"]"#))
    }

    @Test func limitedSSHAsks() async throws {
        for (users, change) in [
            (nil, { $0.isLimited = true; $0.setUsers(.only("root"), for: "g-servers") }), (#"{"g-servers":["root","web"]}"#, { $0.setUsers(.only("root"), for: "g-servers") }),
            (#"{"g-servers":[]}"#, { $0.setUsers(.only("root"), for: "g-servers") }),
        ] as [(String?, (PolicyEditModel) -> Void)] {
            let scene = try await PolicyScene(sshText(users))
            let form = try await form(scene, own: nas)
            change(form)
            #expect(try await ask(scene, form).prefix(3) == [loses, changing, "SSH access: servers: root"])
            #expect(form.question?.selfLockout != nil)
        }
        let scene = try await PolicyScene(sshText(#"{"g-servers":["root"]}"#))
        let form = try await form(scene)
        form.setUsers(.only("web, root"), for: "g-servers")
        scene.server.answer(put, 200, sshText(#"{"g-servers":["root","web"]}"#))
        await form.save()
        #expect(form.question == nil && scene.writes == [put])
    }

    @Test func anyUserAsks() async throws {
        // The star is the server's own word for it.
        for users in [SSHUsers.any, .only("*")] {
            let scene = try await PolicyScene(sshText(#"{"g-servers":["root"]}"#))
            let form = try await form(scene)
            form.setUsers(users, for: "g-servers")
            #expect(try await ask(scene, form).first == "Whoever is in servers can sign in on the destinations as any user.")
        }
    }

    /// The same access as full.
    @Test func aNewPolicyForAnyUserAsks() async throws {
        for isOn in [true, false] {
            let scene = try await PolicyScene()
            let (_, form) = try await newForm(scene)
            form.choose(protocol: ssh)
            form.isLimited = true
            form.setUsers(.any, for: "g-servers")
            form.isEnabled = isOn
            #expect(try await ask(scene, form).prefix(isOn ? 1 : 3) == (isOn ? [] : [staysOff, onceOn]) + ["Whoever is in servers can sign in on the destinations as any user."])
        }
    }

    @Test func leavingSSHSaysThatTheUsersGo() async throws {
        let scene = try await PolicyScene(sshText(#"{"g-servers":["root"]}"#))
        let form = try await form(scene)
        form.choose(protocol: "tcp")
        form.portsText = "22"
        let words = try await ask(scene, form)
        #expect(words.prefix(4) == [loses, "The limit to certain SSH users goes with it: servers: root", changing, "Protocol: TCP"])
    }

    // MARK: Questions

    @Test func narrowerPortsAsk() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.portsText = "443"
        #expect(try await ask(scene, form) == [loses, changing, "Ports: 443", "Sources: servers. This includes: 1 peer.", "Destinations: lab. This includes: 1 peer."])
        #expect(form.question?.selfLockout == nil)
    }

    @Test func widerPortsDoNotAsk() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.portsText = "80-90, 443"
        let saved = fullPolicyText(ruleText(more: #","port_ranges":[{"start":80,"end":90},{"start":443,"end":443}]"#))
        scene.server.answer(put, 200, saved)
        scene.show(saved, after: put)
        await form.save()
        #expect(form.question == nil && scene.writes == [put])
        // The page shows what came back.
        #expect(scene.policies.list?.items.first?.rules?.first?.portRanges?.count == 2)
    }

    @Test func changingTheProtocolAsks() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene, own: nas)
        form.choose(protocol: "udp")
        #expect(try await ask(scene, form).prefix(3) == [loses, changing, "Protocol: UDP"])
        #expect(form.question?.selfLockout.map(text) == text(PolicyQuestions.lockout))
        form.choose(protocol: "all")
        #expect(try await ask(scene, form).prefix(3) == ["This policy allows every protocol on every port then.", changing, "Protocol: All protocols"])
        #expect(form.question?.selfLockout == nil)
    }

    @Test func whatTakesAccessAwayAsks() async throws {
        for (change, line) in [
            ({ $0.toggle(group: "g-lab", .source); $0.toggle(group: "g-servers", .source) }, "Sources, added: lab"), ({ $0.choose(.peer, .destination); $0.choose(peer: "p2", .destination) }, "Destinations, added: router"),
            ({ $0.isBidirectional = false }, "Direction: Only from source to destination"), ({ $0.checkIDs = ["c1"] }, "Posture checks, added: current client"), ({ $0.isEnabled = false }, "State: Off"),
        ] as [((PolicyEditModel) -> Void, String)] {
            let scene = try await PolicyScene(fullPolicyText(ruleText(bothWays: true)))
            let form = try await form(scene)
            change(form)
            #expect(try await ask(scene, form).prefix(3) == [loses, changing, line])
        }
        // More sources or another name do not.
        for change in [{ $0.toggle(group: "g-lab", .source) }, { $0.name = "shop" }, { $0.isBidirectional = true }] as [(PolicyEditModel) -> Void] {
            let scene = try await PolicyScene(fullPolicyText(checks: #"["c1"]"#))
            let form = try await form(scene)
            change(form)
            scene.server.answer(put, 422, #"{"message":"no"}"#)
            await form.save()
            #expect(form.question == nil && scene.writes == [put])
        }
    }

    @Test func aPolicyThatStaysOffSaysSo() async throws {
        let scene = try await PolicyScene(fullPolicyText(isOn: false))
        let form = try await form(scene, own: nas)
        form.choose(protocol: "all")
        // Nobody asks again when it goes on.
        #expect(try await ask(scene, form).prefix(5) == [staysOff, onceOn, "This policy allows every protocol on every port then.", changing, "Protocol: All protocols"])
        #expect(form.question?.selfLockout == nil)
        // It gives no access that could be lost.
        form.choose(protocol: "tcp")
        form.portsText = "80"
        scene.server.answer(put, 422, #"{"message":"no"}"#)
        await form.save()
        #expect(form.questionCount == 1 && scene.writes == [put])
    }

    /// The switch and another change in one save.
    @Test func switchingOnLosesNothing() async throws {
        let scene = try await PolicyScene(fullPolicyText(isOn: false))
        let form = try await form(scene, own: nas)
        form.isEnabled = true
        form.toggle(group: "g-All", .source)
        form.toggle(group: "g-All", .destination)
        form.portsText = "443"
        let words = try await ask(scene, form)
        #expect(words.prefix(4) == [allowsOnceOn, "This policy goes from All to All, so what it allows counts between all peers in the network.", changing, "State: On"])
        #expect(!words.contains(loses) && form.question?.selfLockout == nil)
        // Without the wide part there is nothing to ask.
        form.toggle(group: "g-All", .destination)
        scene.server.answer(put, 422, #"{"message":"no"}"#)
        await form.save()
        #expect(form.questionCount == 1 && scene.writes == [put])
    }

    @Test func switchingOffOpensNothing() async throws {
        let everybody: (PolicyEditModel) -> Void = { form in PolicyNames.End.allCases.forEach { form.toggle(group: "g-All", $0) } }
        for (policy, change) in [
            (fullPolicyText(), everybody), (fullPolicyText(), { $0.choose(protocol: "all") }), (sshText(#"{"g-servers":["root"]}"#), { $0.isLimited = false }),
            (sshText(#"{"g-servers":["root"]}"#), { $0.setUsers(.any, for: "g-servers") }), (fullPolicyText(checks: #"["c1"]"#), { $0.checkIDs = [] }),
        ] as [(String, (PolicyEditModel) -> Void)] {
            let scene = try await PolicyScene(policy)
            let form = try await form(scene, own: nas)
            change(form)
            form.isEnabled = false
            let words = try await ask(scene, form)
            #expect(words.prefix(2) == [loses, onceOn] && words.contains("State: Off"))
            #expect(form.question?.selfLockout != nil)
        }
    }

    @Test func switchingABlockSaysWhatItDoes() async throws {
        for (isOn, sentence) in [
            (true, "This policy blocks traffic. Without it, traffic that it blocked may be allowed."),
            (false, "This policy blocks traffic. As soon as it is on, its two sides may no longer reach each other, even if another policy allows it."),
        ] {
            let scene = try await PolicyScene(fullPolicyText(isOn: isOn, ruleText(action: "drop", isOn: isOn)))
            let form = try await form(scene, own: nas)
            form.isEnabled = !isOn
            form.portsText = "443"
            #expect(try await ask(scene, form).prefix(2) == [sentence, changing])
            #expect((form.question?.selfLockout != nil) == !isOn)
        }
    }

    @Test func aPostureCheckLessAsks() async throws {
        let fewer = "Sources no longer have to pass the posture checks that you take away, so this policy can allow access for more devices."
        for (isOn, first) in [(true, [fewer]), (false, [staysOff, onceOn, fewer])] {
            let scene = try await PolicyScene(fullPolicyText(isOn: isOn, checks: #"["c1"]"#, ruleText(isOn: isOn)))
            let form = try await form(scene, own: nas)
            form.checkIDs = []
            #expect(try await ask(scene, form).prefix(first.count + 2) == first + [changing, "Posture checks, removed: current client"])
            #expect(form.question?.selfLockout == nil)
        }
    }

    /// Only possible with two people, the form offers no action.
    @Test func aBlockThatAllowsNowSaysHowMuch() throws {
        func risks(_ rule: (String) -> String) throws -> PolicyQuestions.Risks {
            let (before, after) = (try #require(PolicyDraft(try policy(fullPolicyText(rule("drop"))))), try #require(PolicyDraft(try policy(fullPolicyText(rule("accept"))))))
            return PolicyQuestions.Risks(from: before, to: after, idsOfAll: ["g-All"])
        }
        let all = #"[{"id":"g-All","name":"All"}]"#
        #expect(try risks { ruleText(from: "\"sources\":\(all)", to: "\"destinations\":\(all)", action: $0) }.connectsAll)
        #expect(try risks { ruleText(action: $0, protocolName: ssh, more: #","ports":["22"]"#) }.opensFullSSH)
        #expect(try risks { ruleText(action: $0, protocolName: ssh, more: #","ports":["22"],"authorized_groups":{"g-servers":[]}"#) }.anyUserGroupIDs == ["g-servers"])
        #expect(try !risks { ruleText(action: $0) }.connectsAll)
    }

    @Test func fullAccessIsPromisedOnlyWhereItCounts() async throws {
        for (action, isOn, says) in [("accept", true, true), ("drop", true, false), ("accept", false, false)] {
            let scene = try await PolicyScene(fullPolicyText(ruleText(action: action, protocolName: ssh, more: #","ports":["22"]"#)))
            let form = try await form(scene)
            form.isEnabled = isOn
            #expect((form.fullAccessNote != nil) == says, "\(action) \(isOn)")
        }
    }

    @Test func allToAllAsks() async throws {
        let everybody = "This policy goes from All to All, so what it allows counts between all peers in the network."
        let scene = try await PolicyScene()
        let (_, form) = try await newForm(scene)
        form.toggle(group: "g-All", .source)
        scene.server.answer(post, 422, #"{"message":"no"}"#)
        await form.save()
        #expect(form.question == nil && scene.writes == [post])
        form.toggle(group: "g-All", .destination)
        await form.save()
        #expect(try words(form).prefix(2) == [everybody, "Allows: All protocols"])
        #expect(scene.writes == [post])

        let other = try await PolicyScene(fullPolicyText(ruleText(from: #""sources":[{"id":"g-All","name":"All"}]"#)))
        let old = try await self.form(other)
        old.toggle(group: "g-All", .destination)
        #expect(try await ask(other, old).first == everybody)
    }

    /// What the app cannot know, it says.
    @Test func withoutAFreshLookTheQuestionSaysSo() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.isEnabled = false
        scene.server.answer("GET /api/groups", 500)
        #expect(try await ask(scene, form).suffix(2) == ["Carnelian could not load everything again, so this may be out of date.", text(PolicyQuestions.unknownDevice)])
    }

    // MARK: Missing things

    @Test func aDeletedGroupStopsAndIsNamed() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.toggle(group: "g-lab", .source)
        scene.server.answer("GET /api/groups", 200, "[\(groupText("servers", ["p1"])),\(groupText("All", []))]")
        await form.save()
        #expect(scene.writes.isEmpty)
        #expect(text(form.noticeTitle) == stopped)
        #expect(form.noticeSentences.map(text) == ["Carnelian does not find these groups on the server: lab. Someone may have deleted them, or they are so new that they are not in the list yet. Look at the choice before you save again."])
        // It stays chosen until the user takes it away, and can be seen.
        #expect(form.source.groupIDs == ["g-servers", "g-lab"])
        #expect(form.groupChoices(.source).first { $0.id == "g-lab" } == PolicyEditModel.Choice(id: "g-lab", name: "lab", isListed: false))
    }

    @Test func aDeletedPeerStopsAndIsNamed() async throws {
        let scene = try await PolicyScene()
        let (_, form) = try await newForm(scene)
        form.choose(.peer, .destination)
        form.choose(peer: "p2", .destination)
        scene.peers.show(peerText())
        await form.save()
        #expect(scene.writes.isEmpty && text(form.noticeTitle) == "The policy was not created")
        #expect(form.noticeSentences.map(text) == ["Carnelian does not find this peer on the server: router. Someone may have deleted it. Look at the choice before you save again."])
        // Without the list nobody can tell.
        scene.server.answer("GET /api/peers", 403)
        await form.save()
        #expect(scene.writes.isEmpty && form.noticeSentences.map(text) == ["Carnelian cannot read the peers now, so it can only save the one that the policy has already."])
    }

    /// The question loads the peers again, and then the list has no name for it any more.
    @Test func aPeerThatWentBeforeTheQuestionIsNamed() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.choose(.peer, .destination)
        form.choose(peer: "p2", .destination)
        scene.peers.show(peerText())
        _ = try await ask(scene, form)
        let gone = "Carnelian does not find this peer on the server: router. Someone may have deleted it. Look at the choice before you save again."
        await (try #require(form.question)).perform()
        #expect(scene.writes.isEmpty && form.noticeSentences.map(text) == [gone])
        #expect(form.peerChoices(.destination).contains { $0.id == "p2" && $0.name == "router" && !$0.isListed })
        // The same without a change in between.
        _ = await form.save()
        await (try #require(form.question)).perform()
        #expect(scene.writes.isEmpty && form.noticeSentences.map(text) == [gone])
    }

    @Test func whatCannotBeListedStays() async throws {
        let scene = try await PolicyScene(fullPolicyText(checks: #"["c1"]"#))
        scene.server.answer("GET /api/posture-checks", 403)
        scene.server.answer("GET /api/groups", 403)
        let fresh = PolicyStore(session: try scene.session), groups = GroupStore(session: try scene.session)
        let sheet = PolicyFormSheet(policies: fresh, groups: groups, peers: scene.peerStore) { [] }
        await sheet.edit("x1", try scene.session)
        let form = try #require(sheet.form)
        #expect(!form.canChooseChecks && !form.hasGroupList)
        #expect(form.groupChoices(.source).map(\.name) == ["servers"])
        form.name = "shop"
        scene.server.answer(put, 200, fullPolicyText(name: "shop", checks: #"["c1"]"#))
        await form.save()
        #expect(try sent(scene, put)["source_posture_checks"] == json(#"["c1"]"#))
        #expect(try rule(scene, put)["sources"] == json(#"["g-servers"]"#))
    }

    // MARK: Somebody else

    @Test func aConflictShowsBothSides() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.portsText = "80, 443, 8080"
        // Only the other person changed the direction and the name.
        scene.show(fullPolicyText(name: "site", ruleText(bothWays: true, more: #","ports":["80","443","22"]"#)))
        await form.save()
        #expect(scene.writes.isEmpty && form.question == nil && !form.canSave)
        #expect(form.conflicts.map(\.id) == ["bidirectional", "ports"])
        #expect(form.conflicts.map { [text($0.title), text($0.mine), text($0.theirs)] } == [
            ["Direction", "Only from source to destination", "Both ways"], ["Ports", "80, 443, 8080", "22, 80, 443"],
        ])
        #expect(text(form.noticeTitle) == "This policy is different on the server now")
        form.keepsOwn = ["bidirectional": false]
        #expect(!form.canSave)
        form.keepsOwn["ports"] = true
        await form.save()
        // Their port 22 goes, so this asks, against the policy as it is now.
        #expect(scene.writes.isEmpty && form.conflicts.isEmpty)
        #expect(try words(form).prefix(3) == [loses, changing, "Ports: 80, 443, 8080"])
        #expect(form.isBidirectional && form.name == "site")
        let saved = fullPolicyText(name: "site", ruleText(bothWays: true, more: #","ports":["80","443","8080"]"#))
        scene.server.answer(put, 200, saved)
        await (try #require(form.question)).perform()
        #expect(scene.writes == [put])
        #expect(try rule(scene, put)["bidirectional"] == .bool(true) && sent(scene, put)["name"] == .string("site"))
    }

    /// The policy changes once more after the answer to the question.
    @Test func aThirdChangeIsAnotherConflict() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.portsText = "443"
        _ = try await ask(scene, form)
        scene.show(fullPolicyText(ruleText(action: "drop")))
        await (try #require(form.question)).perform()
        #expect(scene.writes.isEmpty && form.ending == nil)
        #expect(form.conflicts.map(\.id) == ["action"])
        form.keepsOwn = ["action": true]
        await form.save()
        #expect(try words(form).first == "This policy blocks traffic. With these changes, access can be lost, and traffic that was blocked can be allowed.")
        #expect(try words(form).contains("Effect: Allows"))
    }

    /// The lists of the form are older than what the other person chose.
    @Test func aConflictNamesWhatIsNewInTheLists() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.portsText = "443"
        scene.server.answer("GET /api/posture-checks", 200, #"[{"id":"c1","name":"current client"},{"id":"c2","name":"disk locked"}]"#)
        scene.peers.show(peerText(), peerText("p2", name: "router", groups: ["All", "lab"], ip: "100.64.0.2", ipv6: nil), peerText("p3", name: "printer", groups: ["All"], ip: "100.64.0.3", ipv6: nil))
        scene.show(fullPolicyText(checks: #"["c2"]"#, ruleText(to: #""destinations":null,"destinationResource":{"id":"p3","type":"peer"}"#)))
        await form.save()
        #expect(form.conflicts.map { [text($0.title), text($0.theirs)] } == [["Destinations", "printer"], ["Posture checks", "disk locked"]])
    }

    /// Their protocol with my ports would open all of them.
    @Test func protocolAndPortsAreTakenTogether() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.choose(protocol: ssh)
        scene.show(fullPolicyText(ruleText(protocolName: "udp", more: #","ports":["53"]"#)))
        await form.save()
        #expect(form.conflicts.map(\.id) == ["protocol"])
        #expect(form.conflicts.map { [text($0.title), text($0.mine), text($0.theirs)] } == [["Protocol", "NetBird SSH, full access", "UDP, port 53"]])
        form.keepsOwn = ["protocol": false]
        await form.save()
        #expect(form.protocolName == "udp" && form.portsText == "53" && scene.writes.isEmpty)
        guard case .saved("x1")? = form.ending else { Issue.record("nothing was left to save"); return }
    }

    @Test func sidesThatDoNotFitTogetherStayInTheForm() async throws {
        let scene = try await PolicyScene(sshText(#"{"g-servers":["root"]}"#))
        let form = try await form(scene)
        form.toggle(group: "g-lab", .source)
        form.setUsers(.any, for: "g-lab")
        scene.show(sshText(#"{"g-servers":["web"]}"#))
        await form.save()
        // My sources with their users.
        #expect(form.conflicts.map(\.id) == ["authorized_groups"])
        form.keepsOwn = ["authorized_groups": false]
        await form.save()
        #expect(form.conflicts.isEmpty && form.problems == [.noSSHGroup] && !form.canSave && scene.writes.isEmpty)
        #expect(form.sshUsers == ["g-servers": .only("web")])
        #expect(form.noticeSentences.map(text) == ["The values you chose do not go together yet. Look at the marked parts of the form."])
    }

    @Test func aPolicyThatIsGoneOrNotSafeIsSaid() async throws {
        for (status, body, words) in [
            (404, "{}", "Carnelian does not find it on the server any more. Someone may have deleted it."), (200, fullPolicyText(ruleText(), ruleText()), "Someone else changed the policy, and Carnelian cannot change it safely now."),
            (500, "{}", "The server answered with an error, status 500. Try again later, or check the server’s logs."), (200, "{}", "Carnelian could not check the policy, so it changed nothing. Try again."),
        ] {
            let scene = try await PolicyScene()
            let form = try await form(scene)
            form.name = "shop"
            scene.server.answer(one, status, body)
            await form.save()
            #expect(scene.writes.isEmpty && text(form.noticeTitle) == stopped && form.attemptCount == 1)
            #expect(form.noticeSentences.first.map(text) == words)
        }
    }

    // MARK: Unclear answers

    @Test func whatTheServerLeftOutIsNamed() async throws {
        let scene = try await PolicyScene()
        let sheet = PolicyFormSheet(policies: scene.policies, groups: scene.groups, peers: scene.peerStore) { [] }
        await sheet.edit("x1", try scene.session)
        let form = try #require(sheet.form)
        form.toggle(group: "g-lab", .source)
        form.name = "shop"
        scene.server.answer(put, 200, fullPolicyText(name: "shop"))
        scene.show(fullPolicyText(name: "shop"), after: put)
        scene.server.answer(one, 200, fullPolicyText())
        scene.server.answer(one, 200, fullPolicyText(name: "shop"), onceSent: put)
        await form.save()
        guard case .differs(let report)? = form.ending else { Issue.record("\(String(describing: form.ending))"); return }
        #expect(text(report.title) == "“shop” is not as you saved it")
        #expect(report.sentences.map(text) == ["The server has something else than Carnelian sent. It may have left something out, or someone else changed the policy.", "This is different now:", "Sources, removed: lab"])
        sheet.form = nil
        #expect(sheet.report.map { text($0.title) } == "“shop” is not as you saved it" && sheet.noticeCount == 1)
        await scene.policies.load()
        #expect(sheet.report == nil)
    }

    @Test func aLostChangeIsLookedAt() async throws {
        let saved = fullPolicyText(name: "shop")
        for (now, title, isSaved) in [(saved, nil, true), (fullPolicyText(), "The change is not on the server so far", false), (nil, "The change may not have been saved completely.", false)] as [(String?, String?, Bool)] {
            let scene = try await PolicyScene()
            let form = try await form(scene)
            form.name = "shop"
            scene.server.fail(put, URLError(.networkConnectionLost))
            scene.server.answer(one, now == nil ? 500 : 200, now ?? "{}", onceSent: put)
            await form.save()
            #expect(form.hasNotice != isSaved)
            if let title { #expect(text(form.noticeTitle) == title) }
            if case .saved? = form.ending { #expect(isSaved) } else { #expect(!isSaved && form.canSave && form.closingReport != nil) }
        }
    }

    /// A slow server makes the change after all, and the user wants the old name back.
    @Test func theOldValuesCanBeSavedAfterALateChange() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.name = "shop"
        scene.server.fail(put, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.saved == .notThere && scene.writes == [put])
        scene.show(fullPolicyText(name: "shop"))
        form.name = "web"
        #expect(form.canSave)
        scene.server.stopFailing(put)
        scene.server.answer(put, 200, fullPolicyText())
        await form.save()
        #expect(scene.writes == [put, put])
        #expect(try sent(scene, put)["name"] == .string("web"))
        guard case .saved("x1")? = form.ending else { Issue.record("not saved"); return }
    }

    /// The clear no is only about the second one.
    @Test func aRefusalDoesNotSettleTheChangeBefore() async throws {
        for arrives in ["never", "before", "after"] {
            let scene = try await PolicyScene()
            let form = try await form(scene)
            form.name = "shop"
            scene.server.fail(put, URLError(.networkConnectionLost))
            await form.save()
            #expect(form.saved == .notThere)
            scene.server.stopFailing(put)
            scene.server.answer(put, 422, #"{"message":"no"}"#)
            form.name = "store"
            if arrives == "before" { scene.show(fullPolicyText(name: "shop")) }
            if arrives == "after" { scene.server.answer(one, 200, fullPolicyText(name: "shop"), onceSent: put) }
            await form.save()
            #expect(scene.writes == [put, put] && form.canSave && form.quote == "“no”")
            let latest = ["The latest attempt did not work.", "The server gave this reason:"]
            if arrives == "never" {
                #expect(text(form.noticeTitle) == "The change is not on the server so far")
                #expect(form.noticeSentences.map(text) == ["The server did not confirm the change and does not have it so far. A slow server can still make the change, so Carnelian looks at the policy first if you save again."] + latest)
                #expect(form.closingReport.map { text($0.title) } == "Result unknown for “web”")
            } else {
                let words = "The server has an earlier change from this form, but not the latest one."
                #expect(text(form.noticeTitle) == "Only some of your changes were saved")
                #expect(form.noticeSentences.map(text) == [words] + latest)
                #expect(form.closingReport.map { [$0.title] + $0.sentences }?.map(text) == ["Only some of your changes were saved", words])
            }
        }
    }

    /// Somebody else overwrites the late change, or only something beside it, before the next refusal or during it.
    @Test(arguments: [true, false], [true, false]) func anEarlierChangeIsOnlyNamedWhileItIsThere(_ isOverwritten: Bool, _ isDuring: Bool) async throws {
        let scene = try await PolicyScene()
        func policy(_ description: String, isOn: Bool = true) -> String { fullPolicyText(isOn: isOn).replacing(#""description":"""#, with: #""description":"\#(description)""#, maxReplacements: 1) }
        let form = try await form(scene)
        form.description = "for the shop"
        scene.server.fail(put, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.saved == .notThere)
        scene.server.stopFailing(put)
        scene.server.answer(put, 422, #"{"message":"no"}"#)
        form.name = "store"
        scene.show(policy("for the shop"))
        await form.save()
        #expect(form.saved == .earlier && scene.writes == [put, put])
        let next = isOverwritten ? policy("by Kim") : policy("for the shop", isOn: false)
        if isDuring { scene.server.answer(one, 200, next, onceSent: put) } else { scene.show(next) }
        await form.save()
        #expect(scene.writes == [put, put, put] && form.quote == "“no”" && form.canSave)
        #expect(text(form.noticeTitle) == (isOverwritten ? stopped : "Only some of your changes were saved"))
        #expect((form.closingReport == nil) == isOverwritten)
    }

    /// The same with a new policy.
    @Test func aRefusalDoesNotSettleTheAttemptBefore() async throws {
        for hasOld in [false, true] {
            let scene = try await PolicyScene()
            let (sheet, form) = try await newForm(scene)
            if hasOld { scene.show(fullPolicyText(), fullPolicyText(id: "x0", name: "shop")) }
            scene.server.fail(post, URLError(.networkConnectionLost))
            await form.save()
            scene.server.stopFailing(post)
            scene.server.answer(post, 422, #"{"message":"no"}"#)
            await form.save()
            #expect(scene.writes == [post, post] && form.saved == (hasOld ? .taken : .notThere) && form.quote == "“no”")
            #expect(text(form.noticeTitle) == (hasOld ? "There is no new policy with this name yet" : "The policy is not in the list so far"))
            #expect(form.noticeSentences.map(text).dropFirst() == ["The latest attempt did not work.", "The server gave this reason:"])
            sheet.form = nil
            #expect(scene.policies.lost.finding == .notThere && scene.policies.lost.noticeCount == 1)
        }
    }

    /// The policy that becomes one for SSH gets port 22 only once, and a second save must not take it away.
    @Test func theSSHPortStaysOnASecondSave() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.choose(protocol: ssh)
        _ = try await ask(scene, form)
        scene.server.fail(put, URLError(.networkConnectionLost))
        await (try #require(form.question)).perform()
        #expect(form.saved == .notThere && scene.writes == [put])
        #expect(try rule(scene, put)["ports"] == json(#"["22"]"#))
        // The slow server makes it after all.
        scene.show(sshText(nil))
        await form.save()
        #expect(scene.writes == [put] && form.questionCount == 1)
        guard case .saved("x1")? = form.ending else { Issue.record("not saved"); return }
    }

    @Test func anSSHPortFromAConflictStays() async throws {
        let scene = try await PolicyScene(sshText(nil, ports: #"["2222"]"#))
        let form = try await form(scene)
        form.isBidirectional = true
        scene.show(sshText(nil, ports: #"["2200"]"#))
        await form.save()
        #expect(form.conflicts.map(\.id) == ["ports"])
        form.keepsOwn = ["ports": true]
        await form.save()
        await (try #require(form.question)).perform()
        #expect(try rule(scene, put)["ports"] == json(#"["2222"]"#))
    }

    /// The first change arrives late, after the user took the port of the other person.
    @Test func aPickedSSHPortOutlivesALateChange() async throws {
        let scene = try await PolicyScene(sshText(nil, ports: #"["2222"]"#))
        let form = try await form(scene)
        form.isBidirectional = true
        scene.server.fail(put, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.saved == .notThere)
        scene.show(sshText(nil, ports: #"["2200"]"#))
        await form.save()
        #expect(form.conflicts.map(\.id) == ["ports"])
        form.keepsOwn = ["ports": false]
        scene.show(sshText(nil, bothWays: true, ports: #"["2222"]"#))
        await form.save()
        #expect(try words(form).contains("Ports: 2200"))
    }

    /// Only what was sent can arrive late, not what a question was about.
    @Test func aCancelledQuestionDoesNotHideALateChange() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.portsText = "443"
        _ = try await ask(scene, form)
        scene.server.fail(put, URLError(.networkConnectionLost))
        await (try #require(form.question)).perform()
        #expect(form.saved == .notThere)
        form.portsText = "80"
        await form.save()
        #expect(form.questionCount == 2)
        scene.show(fullPolicyText(ruleText(more: #","ports":["443"]"#)))
        await form.save()
        #expect(form.conflicts.isEmpty && form.questionCount == 3 && scene.writes == [put])
        #expect(try words(form).contains("Ports: 80"))
    }

    @Test func aClearRefusalKeepsTheForm() async throws {
        let scene = try await PolicyScene()
        let form = try await form(scene)
        form.portsText = "443"
        _ = try await ask(scene, form)
        // Somebody renames it while the question is open.
        scene.show(fullPolicyText(name: "site"))
        scene.server.answer(put, 422, #"{"message":"no such thing"}"#)
        await (try #require(form.question)).perform()
        #expect(form.ending == nil && form.canSave && form.portsText == "443")
        #expect(text(form.noticeTitle) == stopped && form.quote == "“no such thing”")
    }

    @Test func aRefusalIsNotBelievedWithoutALook() async throws {
        for (now, title) in [(fullPolicyText(), stopped), (nil, "The change may not have been saved completely.")] {
            let scene = try await PolicyScene()
            let form = try await form(scene)
            form.name = "shop"
            scene.server.answer(put, 422, #"{"message":"no such thing"}"#)
            scene.server.answer(one, now == nil ? 500 : 200, now ?? "{}", onceSent: put)
            await form.save()
            #expect(text(form.noticeTitle) == title)
            #expect(form.quote == "“no such thing”")
        }
    }

    @Test(arguments: ["lost", "500", "less"]) func aLostAnswerMayBeTheOne(_ kind: String) async throws {
        let scene = try await PolicyScene()
        let (_, form) = try await newForm(scene)
        form.toggle(group: "g-All", .source)
        let less = fullPolicyText(id: "x2", name: "shop", ruleText(protocolName: "all", bothWays: true, more: ""))
        let whole = less.replacing(#""sources":["#, with: #""sources":[{"id":"g-All","name":"All"},"#)
        switch kind {
        case "lost": scene.server.fail(post, URLError(.networkConnectionLost))
        case "500": scene.server.answer(post, 500)
        default: scene.server.answer(post, 200, less)
        }
        scene.show(fullPolicyText(), fullPolicyText(id: "x3", name: "other"), kind == "less" ? less : whole, after: post)
        await form.save()
        guard case .found(let found)? = form.ending else { Issue.record("\(form.saved)"); return }
        #expect(found.map(\.id) == ["x2"] && scene.writes == [post])
        #expect(form.foundSentences(found).map(text) == ["The server did not confirm the new policy. “shop” is in the list now and may be the one."]
            + (kind == "less" ? ["It is not as you entered it.", "This is different now:", "Sources, removed: All"] : []) + ["Open it and check what it allows."])
    }

    @Test func withoutAListNothingNewIsOffered() async throws {
        let scene = try await PolicyScene(), session = try scene.session
        func sheet(_ policies: PolicyStore) -> PolicyFormSheet { PolicyFormSheet(policies: policies, groups: scene.groups, peers: scene.peerStore) { [] } }
        #expect(sheet(scene.policies).offersNew(session))
        #expect(!sheet(PolicyStore(session: session)).offersNew(session))
    }

    /// The page in its place would take the question away half way.
    @Test func theFormStaysUnderItsQuestion() throws {
        let found = PolicyEditModel.Ending.found([try policy()])
        #expect(PolicyEditView.found(found, isAsking: true) == nil && PolicyEditView.found(found, isAsking: false)?.count == 1)
        // It does not close either, the page comes after the question.
        #expect(!PolicyEditView.isDone(found) && PolicyEditView.isDone(.saved("x1")) && !PolicyEditView.isDone(nil))
        #expect(PolicyEditView.found(.saved("x1"), isAsking: false) == nil)
    }

    @Test func aPolicyFromBeforeIsNotTheNewOne() async throws {
        let scene = try await PolicyScene()
        let (sheet, form) = try await newForm(scene)
        scene.show(fullPolicyText(), fullPolicyText(id: "x0", name: "shop"))
        scene.server.fail(post, URLError(.timedOut))
        await form.save()
        #expect(form.ending == nil && form.saved == .taken && form.canSave)
        #expect(text(form.noticeTitle) == "There is no new policy with this name yet")
        // The first one was only slow, so there is no second one.
        sheet.form = nil
        #expect(scene.policies.lost.finding == .notThere && scene.policies.lost.noticeCount == 1)
        scene.show(fullPolicyText(), fullPolicyText(id: "x0", name: "shop"), fullPolicyText(id: "x9", name: "shop"))
        await sheet.startNew(try scene.session)
        #expect(sheet.form == nil && scene.policies.lostPolicies.map(\.id) == ["x9"])
        #expect(scene.writes == [post])
        await sheet.startNew(try scene.session)
        #expect(sheet.form != nil)
    }

    @Test func anUnknownResultIsNeverRepeatedBlindly() async throws {
        let scene = try await PolicyScene()
        let (_, form) = try await newForm(scene)
        scene.server.fail(post, URLError(.networkConnectionLost))
        scene.server.answer(list, 500, onceSent: post)
        await form.save()
        await form.save()
        #expect(form.saved == .unknown && scene.writes == [post])
        #expect(text(form.noticeTitle) == "The policy may have been created")
        scene.show(fullPolicyText())
        await form.save()
        #expect(scene.writes == [post, post] && form.saved == .notThere)
        #expect(text(form.noticeTitle) == "The policy is not in the list so far")
    }

    /// Only the list right before sending has it, and after the no for the other policy no list follows.
    @Test func aPolicyThatTurnsUpBeforeARefusalOfAnotherFormIsNamed() async throws {
        let scene = try await PolicyScene()
        let (sheet, form) = try await newForm(scene)
        scene.server.fail(post, URLError(.networkConnectionLost))
        await form.save()
        sheet.form = nil
        let (_, second) = try await newForm(scene)
        second.name = "office"
        scene.server.stopFailing(post)
        scene.server.answer(post, 422, #"{"message":"no more"}"#)
        scene.show(fullPolicyText(), fullPolicyText(id: "x9", name: "shop"))
        await second.save()
        #expect(second.ending == nil && scene.writes == [post, post])
        #expect(scene.policies.lostPolicies.map(\.id) == ["x9"])
    }

    @Test func aRefusedPolicyHasTheReason() async throws {
        let scene = try await PolicyScene()
        let (_, form) = try await newForm(scene)
        scene.server.answer(post, 422, #"{"message":"no more"}"#)
        await form.save()
        #expect(text(form.noticeTitle) == "The policy was not created" && form.quote == "“no more”" && form.canSave)
    }

    // MARK: A lock in between

    @Test(arguments: [true, false], [true, false]) func noteAfterALock(_ isNew: Bool, _ works: Bool) async throws {
        let scene = try await PolicyScene(), gate = Gate(), line = isNew ? post : put
        let form = isNew ? try await newForm(scene).1 : try await form(scene)
        form.name = "shop"
        scene.server.answer(line, works ? 200 : 403, isNew ? fullPolicyText(id: "x2", name: "shop", ruleText(protocolName: "all", bothWays: true, more: "")) : fullPolicyText(name: "shop"))
        gate.close()
        scene.server.hold(line, at: gate)
        let change = Task { await form.save() }
        await gate.waitForArrival()
        scene.peers.model.lock()
        gate.open()
        await change.value
        let note = try #require(scene.peers.app.changes.note)
        #expect(note == ConfirmedChanges.Note(change: isNew ? .newPolicy : .policy, isDone: works))
        #expect(!text(ChangeNoteView(note: note).text).contains("shop"))
        #expect(scene.policies.lost.finding == nil)
    }

    /// The app wanted to ask first, so nothing was sent.
    @Test(arguments: [true, false]) func aLockBeforeTheQuestionSaysThatNothingWasSent(_ isNew: Bool) async throws {
        let scene = try await PolicyScene(), gate = Gate()
        let form = isNew ? try await newForm(scene).1 : try await form(scene)
        if isNew { PolicyNames.End.allCases.forEach { form.toggle(group: "g-All", $0) } } else { form.portsText = "443" }
        gate.close()
        scene.server.hold(isNew ? "GET /api/groups" : one, at: gate)
        let change = Task { await form.save() }
        await gate.waitForArrival()
        scene.peers.model.lock()
        gate.open()
        await change.value
        #expect(scene.writes.isEmpty)
        let note = try #require(scene.peers.app.changes.note)
        #expect(note == ConfirmedChanges.Note(change: isNew ? .newPolicy : .policy, isDone: false, isUnsent: true))
        let view = ChangeNoteView(note: note)
        #expect(text(view.title) == "Nothing was sent")
        #expect(text(view.text) == "The page was gone before Carnelian sent anything to the server. Open the form again if you still want to save the policy.")
    }

    /// Then the change from before can still be on its way.
    @Test func afterALostAnswerTheNoteStaysCareful() async throws {
        let scene = try await PolicyScene(), gate = Gate()
        let form = try await form(scene)
        form.portsText = "443"
        _ = try await ask(scene, form)
        scene.server.fail(put, URLError(.networkConnectionLost))
        await (try #require(form.question)).perform()
        gate.close()
        scene.server.hold(one, at: gate)
        let arrivals = gate.arrivals, change = Task { await form.save() }
        await gate.waitForArrival(arrivals + 1)
        scene.peers.model.lock()
        gate.open()
        await change.value
        #expect(scene.peers.app.changes.note == ConfirmedChanges.Note(change: .policy, isDone: false))
    }

    @Test func aQuestionDoesNotKeepTheForm() async throws {
        let scene = try await PolicyScene(), sheet = PolicyFormSheet(policies: scene.policies, groups: scene.groups, peers: scene.peerStore) { [] }
        await sheet.edit("x1", try scene.session)
        weak let form = sheet.form
        form?.isEnabled = false
        await form?.save()
        #expect(form?.question != nil)
        sheet.form = nil
        #expect(form == nil)
    }

    @Test func aFormThatIsGoneLeavesANote() async throws {
        for stays in [true, false] {
            let scene = try await PolicyScene(), gate = Gate()
            let sheet = PolicyFormSheet(policies: scene.policies, groups: scene.groups, peers: scene.peerStore) { [] }
            await sheet.edit("x1", try scene.session)
            let form = try #require(sheet.form)
            form.name = "shop"
            scene.server.answer(put, 200, fullPolicyText(name: "shop"))
            gate.close()
            scene.server.hold(put, at: gate)
            let change = Task { await form.save() }
            await gate.waitForArrival()
            if !stays { sheet.form = nil }
            gate.open()
            await change.value
            #expect(scene.peers.app.changes.note == (stays ? nil : ConfirmedChanges.Note(change: .policy, isDone: true)))
        }
    }
}

struct SearchFieldTests {
    /// The form for a policy can have three of them.
    @Test func theSpokenLabelNamesTheSection() {
        #expect(text(SearchField.spoken(in: nil)) == "Search")
        #expect(PolicyNames.End.allCases.map { text(SearchField.spoken(in: PolicyText.sideTitle($0))) } == ["Search, Sources", "Search, Destinations"])
        #expect(text(SearchField.spoken(in: PolicyText.checksTitle)) == "Search, Posture checks")
    }
}
