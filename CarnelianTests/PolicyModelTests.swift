import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

/// An open server with the policy "web" from servers (nas, p1) to lab (router, p2).
final class PolicyScene {
    let peers: PeerScene
    let policies: PolicyStore
    let groups: GroupStore
    let peerStore: PeerStore
    var server: FakeServer { peers.server }
    var writes: [String] { peers.writes }
    var session: ServerSession { get throws { try peers.session } }
    static let list = "GET /api/policies"

    init(_ policy: String = fullPolicyText(), rights: String = #""create":true,"read":true,"update":true,"delete":true"#) async throws {
        let all = #""policies":{"create":true,"read":true,"update":true,"delete":true}"#
        #expect(userWithAllRights.contains(all))
        peers = try await PeerScene(user: userWithAllRights.replacing(all, with: "\"policies\":{\(rights)}"))
        policies = PolicyStore(session: try peers.session)
        groups = GroupStore(session: try peers.session)
        peerStore = PeerStore(session: try peers.session)
        peers.show(peerText(), peerText("p2", name: "router", groups: ["All", "lab"], ip: "100.64.0.2", ipv6: nil))
        server.answer("GET /api/posture-checks", 200, #"[{"id":"c1","name":"current client"}]"#)
        show(policy)
        await policies.load()
        await groups.load()
        await peerStore.load()
    }

    /// The policies from now on, in the list and one by one.
    func show(_ texts: String..., after line: String? = nil) {
        let list = "[\(texts.joined(separator: ","))]"
        if let line { return server.answer(Self.list, 200, list, onceSent: line) }
        server.answer(Self.list, 200, list)
        for text in texts {
            if let id = (try? json(text)).flatMap(Policy.init)?.id { server.answer("GET /api/policies/\(id)", 200, text) }
        }
    }

    /// `own` are the addresses of the device in use.
    func page(own: Set<String> = []) throws -> PolicyModel {
        PolicyModel(policies: policies, groups: groups, peers: peerStore, session: try session) { own }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct PolicyModelTests {
    private let put = "PUT /api/policies/x1", delete = "DELETE /api/policies/x1", one = "GET /api/policies/x1"
    private let nas: Set<String> = ["100.64.0.1"], router: Set<String> = ["100.64.0.2"]
    private let off = fullPolicyText(isOn: false)
    private let lockout = "The device you are using seems to be on one side of this policy. You may lose the connection to this server."
    private let unknownDevice = "Carnelian could not fully read the peers on both sides, so it does not know whether this device is one of them. If it is, you may lose the connection to this server."

    private let notSwitched = "Someone else changed this policy since you saw it, so Carnelian has not switched it."
    private let notDeleted = "Someone else changed this policy since you saw it, so Carnelian has not deleted it."
    private let different = "This is different now:", unchecked = "Carnelian could not check the policy, so it changed nothing. Try again."
    private let outdated = "Carnelian could not load everything again, so this may be out of date."
    private let idle = "This policy is off, so deleting it changes nothing for the traffic."

    private func drop(isOn: Bool) -> String { fullPolicyText(isOn: isOn, ruleText(action: "drop", isOn: isOn)) }
    private func words(_ page: PolicyModel) throws -> [String] { text(try #require(page.question).consequence).components(separatedBy: "\n\n") }

    // MARK: Rights

    @Test func anAuditorSeesNoActions() async throws {
        for (rights, switches, deletes) in [(#""read":true"#, false, false), (#""read":true,"update":true"#, true, false), (#""read":true,"delete":true"#, false, true)] {
            let scene = try await PolicyScene(rights: rights)
            let page = try scene.page(), session = try scene.session, policy = try #require(page.policy("x1"))
            #expect((page.offeredSwitch(policy, session) == .switchOff) == switches)
            #expect(page.offersDeleting(session) == deletes)
            await page.switchPolicy("x1", .switchOff, session)
            #expect((page.question != nil) == switches)
            page.question = nil
            await page.askToDelete("x1", session)
            #expect((page.question != nil) == deletes)
            #expect(scene.writes.isEmpty)
        }
    }

    /// Read-only mode can change while the page is open.
    @Test func readOnlyModeOffersNothing() async throws {
        let scene = try await PolicyScene()
        let page = try scene.page(), policy = try #require(page.policy("x1"))
        #expect(page.offeredSwitch(policy, try scene.session) == .switchOff)
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        let session = try scene.session
        #expect(page.offeredSwitch(policy, session) == nil && !page.offersDeleting(session) && !PolicyRights(session).creates)
        for act in [PolicyQuestions.Act.switchOff, .switchOn] { await page.switchPolicy("x1", act, session) }
        await page.askToDelete("x1", session)
        #expect(page.question == nil && scene.writes.isEmpty)
        // One that is off would be switched on without a question.
        scene.show(off)
        await page.refresh()
        await page.switchPolicy("x1", .switchOn, session)
        #expect(page.policy("x1")?.isOn == false && page.question == nil && scene.writes.isEmpty)
    }

    @Test func severalRulesHaveNoSwitch() async throws {
        for text in [
            fullPolicyText(ruleText(), ruleText(from: #""sources":null"#)), fullPolicyText(ruleText(protocolName: "netbird-vnc")),
            fullPolicyText(ruleText(from: #""sources":null,"sourceResource":{"id":"p1","type":"peer"}"#, protocolName: "netbird-ssh")),
        ] {
            let scene = try await PolicyScene(text)
            let page = try scene.page(), session = try scene.session
            #expect(page.offeredSwitch(try #require(page.policy("x1")), session) == nil)
            await page.switchPolicy("x1", .switchOff, session)
            #expect(page.question == nil && scene.writes.isEmpty)
            #expect(page.offersDeleting(session))
        }
        // Several rules are named before a deletion.
        let scene = try await PolicyScene(fullPolicyText(ruleText(), ruleText(from: #""sources":null"#, action: "drop")))
        let page = try scene.page()
        await page.askToDelete("x1", try scene.session)
        let words = try words(page)
        #expect(words.contains("This policy has several rules. The server can leave source groups out of the later ones, so there may be more sources than you see here."))
        #expect(words.contains("This policy no longer allows access between its two sides. Other policies may still allow it."))
        #expect(words.contains("This policy blocks traffic. Without it, traffic that it blocked may be allowed."))
        // More sources may be there, so nobody knows about this device.
        #expect(words.contains(unknownDevice))
    }

    // MARK: Switching off

    @Test func switchingOffAsks() async throws {
        let scene = try await PolicyScene()
        let page = try scene.page()
        await page.switchPolicy("x1", .switchOff, try scene.session)
        #expect(scene.writes.isEmpty)
        let question = try #require(page.question)
        #expect(text(question.title) == "Switch off the policy “web”?")
        #expect(text(question.actionTitle) == "Switch off policy")
        #expect(try words(page) == [
            "This policy no longer allows access between its two sides. Other policies may still allow it.", "Sources: servers. This includes: 1 peer.", "Destinations: lab. This includes: 1 peer.",
        ])
        #expect(question.selfLockout == nil)
        scene.server.answer(put, 200, off)
        scene.show(off, after: put)
        await question.perform()
        #expect(scene.writes == [put])
        #expect(page.policy("x1")?.isOn == false)
        #expect(page.notice == nil)
    }

    @Test func switchingOffADropSaysWhatItOpens() async throws {
        let scene = try await PolicyScene(drop(isOn: true))
        let page = try scene.page(own: nas)
        await page.switchPolicy("x1", .switchOff, try scene.session)
        #expect(try words(page).first == "This policy blocks traffic. Without it, traffic that it blocked may be allowed.")
        // A block that goes away cuts nobody off.
        #expect(page.question?.selfLockout == nil)
    }

    /// The server gives a conflict if the action is another one than the user saw.
    @Test func aPolicyThatBecameADropAsksAgain() async throws {
        let scene = try await PolicyScene()
        let page = try scene.page()
        await page.switchPolicy("x1", .switchOff, try scene.session)
        let first = try #require(page.question)
        scene.show(drop(isOn: true))
        await first.perform()
        #expect(scene.writes.isEmpty)
        let second = try #require(page.question)
        #expect(second.id != first.id)
        #expect(try words(page).prefix(4) == [
            notSwitched, different, "Effect: Blocks",
            "This policy blocks traffic. Without it, traffic that it blocked may be allowed.",
        ])
        scene.server.answer(put, 200, drop(isOn: false))
        scene.show(drop(isOn: false), after: put)
        await second.perform()
        #expect(scene.writes == [put])
        #expect(page.policy("x1")?.isOn == false)
    }

    @Test func withoutAFreshListTheQuestionSaysSo() async throws {
        let scene = try await PolicyScene()
        let page = try scene.page()
        scene.server.answer("GET /api/groups", 500)
        await page.switchPolicy("x1", .switchOff, try scene.session)
        #expect(try words(page).suffix(2) == ["Carnelian could not load everything again, so this may be out of date.", unknownDevice])
    }

    // MARK: Switching on

    @Test func switchingOnDoesNotAsk() async throws {
        let scene = try await PolicyScene(off)
        let page = try scene.page(own: nas)
        scene.server.answer(put, 200, fullPolicyText())
        scene.show(fullPolicyText(), after: put)
        await page.switchPolicy("x1", .switchOn, try scene.session)
        #expect(page.question == nil)
        #expect(scene.writes == [put])
        #expect(page.policy("x1")?.isOn == true)
        #expect(page.notice == nil && !page.isWorking)
        // Off again right away. The policy is the one the server just sent, or it would be another one than the user saw.
        await page.switchPolicy("x1", .switchOff, try scene.session)
        #expect(page.question.map { text($0.title) } == "Switch off the policy “web”?")
    }

    @Test func switchingOnADropAsks() async throws {
        let scene = try await PolicyScene(drop(isOn: false))
        let page = try scene.page(own: router)
        await page.switchPolicy("x1", .switchOn, try scene.session)
        #expect(scene.writes.isEmpty)
        let question = try #require(page.question)
        #expect(text(question.title) == "Switch on the policy “web”?")
        #expect(try words(page).first == "This policy blocks traffic. As soon as it is on, its two sides may no longer reach each other, even if another policy allows it.")
        #expect(question.selfLockout.map(text) == lockout)
    }

    /// It never goes out blindly, and only what somebody else changed is named.
    @Test func aPolicyThatChangedMeanwhileAsksAgain() async throws {
        let scene = try await PolicyScene(off)
        let page = try scene.page()
        let wider = fullPolicyText(isOn: false, checks: #"["c1"]"#, ruleText(isOn: false, more: ""))
        scene.show(wider)
        await page.switchPolicy("x1", .switchOn, try scene.session)
        #expect(scene.writes.isEmpty)
        #expect(try words(page) == [
            notSwitched, different, "Ports: All ports", "Posture checks, added: current client",
            "This policy allows access from its sources to its destinations as soon as it is on.", "Sources: servers. This includes: 1 peer.", "Destinations: lab. This includes: 1 peer.",
        ])
        let isOn = fullPolicyText(checks: #"["c1"]"#, ruleText(more: ""))
        scene.server.answer(put, 200, isOn)
        scene.show(isOn, after: put)
        await (try #require(page.question)).perform()
        #expect(scene.writes == [put])
        #expect(page.policy("x1")?.isOn == true)
    }

    @Test func aChangeThatCannotBeShownSwitchesNothing() async throws {
        let safe = "Someone else changed the policy, and Carnelian cannot switch it safely now."
        for (list, words) in [
            (nil, "Someone else changed the policy, so Carnelian sent nothing. It could not load the new version. Load the policies again and look at it first."),
            ("[]", "Carnelian does not find it on the server any more. Someone may have deleted it."),
            ("[\(fullPolicyText(isOn: false, ruleText(), ruleText()))]", safe),
        ] as [(String?, String)] {
            let scene = try await PolicyScene(off)
            let page = try scene.page()
            scene.server.answer(one, 200, fullPolicyText(isOn: false, ruleText(isOn: false, more: "")))
            scene.server.answer(PolicyScene.list, list == nil ? 500 : 200, list ?? "{}")
            await page.switchPolicy("x1", .switchOn, try scene.session)
            #expect(page.question == nil && scene.writes.isEmpty)
            let notice = try #require(page.notice)
            #expect(text(notice.title) == "“web” was not switched on")
            #expect(notice.sentences.first.map(text) == words)
            #expect(notice.sentences.count == (words == safe ? 2 : 1))
        }
    }

    /// The question speaks about the policy on screen, not about the one from the first answer.
    @Test func theChangesAreThoseSinceTheUserLooked() async throws {
        let scene = try await PolicyScene(off)
        let page = try scene.page()
        scene.show(fullPolicyText(isOn: false, checks: #"["c1"]"#))
        // Somebody took this back before the list came.
        scene.server.answer(one, 200, fullPolicyText(isOn: false, ruleText(isOn: false, more: "")))
        await page.switchPolicy("x1", .switchOn, try scene.session)
        #expect(try words(page).prefix(3) == [notSwitched, different, "Posture checks, added: current client"])
    }

    @Test func aSixthGroupDoesNotHide() async throws {
        func from(_ names: [String]) -> String { "\"sources\":[" + names.map { #"{"id":"g-\#($0)","name":"\#($0)"}"# }.joined(separator: ",") + "]" }
        let first = ["a", "b", "c", "d", "e"]
        let scene = try await PolicyScene(fullPolicyText(isOn: false, ruleText(from: from(first), isOn: false)))
        let page = try scene.page()
        scene.show(fullPolicyText(isOn: false, ruleText(from: from(first.dropFirst() + ["y", "z"]), isOn: false)))
        await page.switchPolicy("x1", .switchOn, try scene.session)
        #expect(try words(page).prefix(4) == [notSwitched, different, "Sources, added: y, z", "Sources, removed: a"])
    }

    /// The menu was open while a refresh brought the policy as off.
    @Test func theButtonDoesOnlyWhatItSays() async throws {
        let scene = try await PolicyScene()
        let page = try scene.page(), session = try scene.session
        scene.show(off)
        await page.refresh()
        scene.server.answer(put, 200, fullPolicyText())
        await page.switchPolicy("x1", .switchOff, session)
        #expect(scene.writes.isEmpty && page.question == nil)
        scene.show(fullPolicyText())
        await page.refresh()
        await page.switchPolicy("x1", .switchOn, session)
        #expect(scene.writes.isEmpty && page.question == nil)
    }

    @Test func twoTapsAreOneChange() async throws {
        let scene = try await PolicyScene(off), gate = Gate()
        let page = try scene.page(), session = try scene.session
        scene.server.answer(put, 200, fullPolicyText())
        gate.close()
        scene.server.hold(put, at: gate)
        let first = Task { await page.switchPolicy("x1", .switchOn, session) }
        await gate.waitForArrival()
        let second = Task {
            await page.switchPolicy("x1", .switchOn, session)
            await page.askToDelete("x1", session)
        }
        for _ in 0..<50 { await Task.yield() }
        #expect(page.question == nil)
        gate.open()
        await first.value
        await second.value
        #expect(scene.writes == [put] && page.question == nil)
    }

    /// A page shows only one sheet, and the one that stays unseen would block it for good.
    @Test func theFormAndAQuestionTakeTurns() async throws {
        for formIsFirst in [true, false] {
            let scene = try await PolicyScene(), gate = Gate(), session = try scene.session
            let page = try scene.page(), sheet = PolicyFormSheet(policies: scene.policies, groups: scene.groups, peers: scene.peerStore) { [] }
            sheet.takeTurns(with: page)
            gate.close()
            scene.server.hold("GET /api/groups", at: gate)
            let arrivals = gate.arrivals
            let first = Task { if formIsFirst { await sheet.edit("x1", session) } else { await page.askToDelete("x1", session) } }
            await gate.waitForArrival(arrivals + 1)
            let second = Task { if formIsFirst { await page.askToDelete("x1", session) } else { await sheet.edit("x1", session) } }
            for _ in 0..<50 { await Task.yield() }
            gate.open()
            await first.value
            await second.value
            #expect((sheet.form != nil) == formIsFirst && (page.question != nil) == !formIsFirst)
            // As long as the first one is there.
            if formIsFirst { await page.askToDelete("x1", session) } else { await sheet.edit("x1", session) }
            #expect((sheet.form != nil) == formIsFirst && (page.question != nil) == !formIsFirst)
            (sheet.form, page.question) = (nil, nil)
            if formIsFirst { await page.askToDelete("x1", session) } else { await sheet.edit("x1", session) }
            #expect((sheet.form != nil) == !formIsFirst && (page.question != nil) == formIsFirst)
        }
    }

    /// The question named both sides.
    @Test func otherSidesAskAgainBeforeADeletion() async throws {
        for (now, line) in [
            (ruleText(from: #""sources":[{"id":"g-All","name":"All","peers_count":2}]"#), "Sources, added: All"),
            (ruleText(to: #""destinations":null,"destinationResource":{"id":"p2","type":"peer"}"#), "Destinations, added: router"), (ruleText(bothWays: true), "Direction: Both ways"),
        ] {
            let scene = try await PolicyScene()
            let page = try scene.page()
            await page.askToDelete("x1", try scene.session)
            let first = try #require(page.question)
            scene.show(fullPolicyText(now))
            await first.perform()
            #expect(scene.writes.isEmpty && page.question?.id != first.id)
            #expect(try words(page).prefix(3) == [notDeleted, different, line])
        }
    }

    // MARK: Both ways and nobody

    @Test func aPolicyForBothWaysSaysSo() async throws {
        let ends = "This policy no longer allows access between its two sides, in either direction. Other policies may still allow it."
        let scene = try await PolicyScene(fullPolicyText(ruleText(bothWays: true)))
        let page = try scene.page()
        await page.switchPolicy("x1", .switchOff, try scene.session)
        #expect(try words(page).first == ends)
        page.question = nil
        await page.askToDelete("x1", try scene.session)
        #expect(try words(page).first == ends)

        for (action, words) in [
            ("accept", "This policy allows access between its two sides in both directions as soon as it is on."),
            ("drop", "This policy blocks traffic in both directions. As soon as it is on, its two sides may no longer reach each other, even if another policy allows it."),
        ] {
            let scene = try await PolicyScene(off)
            let page = try scene.page()
            scene.show(fullPolicyText(isOn: false, ruleText(action: action, isOn: false, bothWays: true)))
            await page.switchPolicy("x1", .switchOn, try scene.session)
            #expect(try self.words(page).contains("Direction: Both ways"))
            #expect(try self.words(page).contains(words))
        }
        let block = try await PolicyScene(fullPolicyText(ruleText(action: "drop", bothWays: true)))
        let blockPage = try block.page()
        await blockPage.switchPolicy("x1", .switchOff, try block.session)
        #expect(try words(blockPage).first == "This policy blocks traffic. Without it, traffic that it blocked may be allowed in both directions.")
    }

    /// Nobody is not the same as something that could not be read.
    @Test func aSideWithNobodyIsNamed() async throws {
        for (rule, words) in [
            (ruleText(from: #""sources":null"#), ["This policy names no sources.", "Destinations: lab. This includes: 1 peer."]),
            (ruleText(to: #""destinations":[]"#), ["Sources: servers. This includes: 1 peer.", "This policy names no destinations."]),
        ] {
            let scene = try await PolicyScene(fullPolicyText(rule))
            let page = try scene.page(own: nas)
            await page.askToDelete("x1", try scene.session)
            #expect(try self.words(page).dropFirst() == words + ["This cannot be undone."])
            #expect(page.question?.selfLockout == nil)
        }
        let scene = try await PolicyScene(fullPolicyText(ruleText(from: #""sources":[5]"#)))
        let page = try scene.page()
        await page.askToDelete("x1", try scene.session)
        #expect(try words(page).contains("Carnelian could not fully read the sources."))
        #expect(try words(page).contains(unknownDevice))
    }

    /// The server can leave groups out of later rules, so nobody in the answer does not mean nobody.
    @Test func severalRulesDoNotProveThatASideIsEmpty() async throws {
        for (side, title) in [(ruleText(from: #""sources":null"#), "Sources"), (ruleText(to: #""destinations":[]"#), "Destinations")] {
            let scene = try await PolicyScene(fullPolicyText(side, side))
            let page = try scene.page()
            await page.askToDelete("x1", try scene.session)
            let words = try words(page)
            #expect(!words.contains { $0.hasPrefix("This policy names no") })
            #expect(!words.contains { $0.hasPrefix(title) })
            #expect(words.contains(text(PolicyQuestions.laterRules)) && words.contains(unknownDevice))
        }
    }

    /// Emptiness from an old answer proves nothing about this device.
    @Test func anOldEmptySideDoesNotRuleOutThisDevice() async throws {
        for line in [PolicyScene.list, "GET /api/groups"] {
            let scene = try await PolicyScene(fullPolicyText(ruleText(from: #""sources":null"#)))
            let page = try scene.page()
            scene.server.answer(line, 500)
            await page.askToDelete("x1", try scene.session)
            #expect(try words(page).suffix(3) == [outdated, unknownDevice, "This cannot be undone."])
        }
    }

    @Test func aGroupOfResourcesIsNotEmpty() async throws {
        for (peers, resources, words) in [
            ([], 2, "Sources: servers. This includes: 2 network resources."), (["p1"], 1, "Sources: servers. This includes: 1 peer and 1 network resource."), ([], 0, "Sources: servers. This includes: 0 peers."),
        ] as [([String], Int, String)] {
            let scene = try await PolicyScene()
            let list = (0..<resources).map { #"{"id":"s\#($0)","type":"subnet"}"# }.joined(separator: ",")
            let group = groupText("servers", peers).replacing(#""resources":[],"resources_count":0"#, with: #""resources":[\#(list)],"resources_count":\#(resources)"#)
            scene.server.answer("GET /api/groups", 200, "[\(group),\(groupText("lab", ["p2"]))]")
            let page = try scene.page()
            await page.switchPolicy("x1", .switchOff, try scene.session)
            #expect(try self.words(page).contains(words))
        }
    }

    /// The peer can be in the group, too, and the app does not look. So the two are not added.
    @Test func aSinglePeerNextToAGroupIsNotCounted() async throws {
        let scene = try await PolicyScene(fullPolicyText(ruleText(), ruleText(to: #""destinations":null,"destinationResource":{"id":"p1","type":"peer"}"#)))
        let page = try scene.page()
        await page.askToDelete("x1", try scene.session)
        #expect(try words(page).contains("Destinations: lab, nas. This includes: 1 peer."))
    }

    /// "0 peers" would be wrong: the single one is a peer, too.
    @Test func aSinglePeerNextToAnEmptyGroupIsCounted() async throws {
        for (isKnown, more) in [(true, ""), (false, " Carnelian could not read the number of network resources.")] {
            let scene = try await PolicyScene(fullPolicyText(ruleText(), ruleText(to: #""destinations":null,"destinationResource":{"id":"p1","type":"peer"}"#)))
            let lab = groupText("lab", [])
            scene.server.answer("GET /api/groups", 200, "[\(groupText("servers", ["p1"])),\(isKnown ? lab : lab.replacing(#","resources":[],"resources_count":0"#, with: ""))]")
            let page = try scene.page()
            await page.askToDelete("x1", try scene.session)
            #expect(try words(page).contains("Destinations: lab, nas. This includes: 1 peer.\(more)"))
        }
    }

    /// "0 peers" alone would read as if the policy reached nothing.
    @Test func aSingleResourceNextToAnEmptyGroupIsCounted() async throws {
        let scene = try await PolicyScene(fullPolicyText(ruleText(), ruleText(to: #""destinations":null,"destinationResource":{"id":"r1","type":"subnet"}"#)))
        scene.server.answer("GET /api/groups", 200, "[\(groupText("servers", ["p1"])),\(groupText("lab", []))]")
        let page = try scene.page()
        await page.askToDelete("x1", try scene.session)
        #expect(try words(page).contains("Destinations: lab, r1. This includes: 1 network resource."))
    }

    /// The group has one peer, but the sentence names two.
    @Test func theNumberIsNeverLowerThanTheSinglePeersNamed() async throws {
        let singles = ["p1", "p2"].map { ruleText(to: #""destinations":null,"destinationResource":{"id":"\#($0)","type":"peer"}"#) }
        let scene = try await PolicyScene(fullPolicyText(ruleText(), singles[0], singles[1]))
        scene.server.answer("GET /api/groups", 200, "[\(groupText("servers", ["p1"])),\(groupText("lab", ["p2"]))]")
        let page = try scene.page()
        await page.askToDelete("x1", try scene.session)
        #expect(try words(page).contains("Destinations: lab, nas, router. This includes: 2 peers."))
    }

    /// They are all named, so their number is known.
    @Test func severalSinglePeersAndNoGroupAreCounted() async throws {
        func single(_ id: String, _ type: String) -> String { ruleText(to: #""destinations":null,"destinationResource":{"id":"\#(id)","type":"\#(type)"}"#) }
        for (rules, sentence) in [
            ([single("p1", "peer"), single("p2", "peer")], "Destinations: nas, router. This includes: 2 peers."),
            ([single("p1", "peer"), single("r1", "subnet")], "Destinations: nas, r1. This includes: 1 peer and 1 network resource."),
            ([single("e1", "exit_node"), single("e2", "exit_node")], "Destinations: e1, e2"),
        ] {
            let scene = try await PolicyScene(fullPolicyText(rules[0], rules[1]))
            let page = try scene.page()
            await page.askToDelete("x1", try scene.session)
            #expect(try words(page).contains(sentence))
        }
    }

    /// An unknown number of resources is not the same as none.
    @Test func anUnknownNumberOfResourcesIsSaid() async throws {
        for (peers, content) in [(["p1"], "1 peer"), ([], "0 peers")] as [([String], String)] {
            let scene = try await PolicyScene()
            let groups = [groupText("servers", peers), groupText("lab", peers)].map { $0.replacing(#","resources":[],"resources_count":0"#, with: "") }
            scene.server.answer("GET /api/groups", 200, "[\(groups.joined(separator: ","))]")
            let page = try scene.page()
            await page.askToDelete("x1", try scene.session)
            let unknown = "This includes: \(content). Carnelian could not read the number of network resources."
            #expect(try Array(words(page)[1...2]) == ["Sources: servers. \(unknown)", "Destinations: lab. \(unknown)"])
        }
    }

    // MARK: This device

    @Test func aPolicyWithThisDeviceWarns() async throws {
        for own in [nas, router] {
            let scene = try await PolicyScene()
            let page = try scene.page(own: own)
            await page.switchPolicy("x1", .switchOff, try scene.session)
            #expect(page.question?.selfLockout.map(text) == lockout)
            page.question = nil
            await page.askToDelete("x1", try scene.session)
            #expect(page.question?.selfLockout.map(text) == lockout)
        }
        // Neither side.
        let scene = try await PolicyScene(fullPolicyText(ruleText(from: #""sources":[{"id":"g-lab","name":"lab"}]"#)))
        let page = try scene.page(own: nas)
        await page.switchPolicy("x1", .switchOff, try scene.session)
        #expect(try #require(page.question).selfLockout == nil)
        #expect(try !words(page).contains(unknownDevice))
    }

    /// Every peer is in All, even if the group does not show it.
    @Test func theGroupAllIncludesThisDevice() async throws {
        let scene = try await PolicyScene(fullPolicyText(ruleText(to: #""destinations":[{"id":"g-All","name":"All"}]"#)))
        scene.peers.show(#"{"id":"p3","name":"phone","ip":"100.64.0.3"}"#)
        scene.server.answer("GET /api/groups", 200, "[\(groupText("All", [], count: 9))]")
        let page = try scene.page(own: ["100.64.0.3"])
        await page.switchPolicy("x1", .switchOff, try scene.session)
        #expect(page.question?.selfLockout.map(text) == lockout)
    }

    @Test func aPeerListThatCannotBeReadLeavesItOpen() async throws {
        for peers in [nil, "[\(peerText()),5]", #"[{"id":"p9","name":"bare"}]"#] {
            let scene = try await PolicyScene()
            let page = try scene.page()
            scene.server.answer("GET /api/peers", peers == nil ? 500 : 200, peers ?? "{}")
            await page.switchPolicy("x1", .switchOff, try scene.session)
            #expect(try #require(page.question).selfLockout == nil)
            #expect(try words(page).last == unknownDevice)
        }
    }

    // MARK: What the server said

    @Test func aLostSwitchIsNotCalledDone() async throws {
        let reloaded = "The server did not confirm the change. Carnelian loaded the policies again, so you see what the server has now."
        let old = "The server did not confirm the change, so it may have worked or not. Carnelian could not load the policies again, so you may see old values."
        for (now, words) in [(off, reloaded), (nil, old)] as [(String?, String)] {
            let scene = try await PolicyScene(off)
            let page = try scene.page()
            scene.server.fail(put, URLError(.networkConnectionLost))
            if now == nil {
                scene.server.fail(one, URLError(.timedOut), after: put)
                scene.server.answer(PolicyScene.list, 500, onceSent: put)
            }
            await page.switchPolicy("x1", .switchOn, try scene.session)
            #expect(page.notice.map { text($0.title) } == "Result unknown for “web”")
            #expect(page.notice?.sentences.map(text) == [words])
            #expect(scene.writes == [put])
        }
        // It did work.
        let scene = try await PolicyScene(off)
        let page = try scene.page()
        scene.server.fail(put, URLError(.networkConnectionLost))
        scene.server.answer(one, 200, fullPolicyText(), onceSent: put)
        await page.switchPolicy("x1", .switchOn, try scene.session)
        #expect(page.notice == nil && page.policy("x1")?.isOn == true)
    }

    /// The server dropped the posture check on the way. The policy is on, but for more devices than wanted.
    @Test func aPolicyThatCameBackWiderIsNotCalledDone() async throws {
        let scene = try await PolicyScene(fullPolicyText(isOn: false, checks: #"["c1"]"#))
        let page = try scene.page()
        scene.server.answer(put, 200, fullPolicyText())
        scene.server.answer(one, 200, fullPolicyText(), onceSent: put)
        await page.switchPolicy("x1", .switchOn, try scene.session)
        #expect(page.notice.map { text($0.title) } == "“web” is on, but it has changed")
        #expect(page.notice?.sentences.map(text) == ["The server does not have everything as you saw it.", different, "Posture checks, removed: current client"])
        #expect(page.policy("x1")?.isOn == true)
    }

    /// Nothing was sent then, and what is on is not what the user saw.
    @Test func aPolicySomebodyElseSwitchedOnIsNamed() async throws {
        for isKnownAtOnce in [true, false] {
            let scene = try await PolicyScene(off)
            let page = try scene.page()
            let wider = fullPolicyText(ruleText(more: ""))
            scene.show(wider)
            // Off and changed when it was asked for, and on a moment later.
            if !isKnownAtOnce { scene.server.answer(one, 200, fullPolicyText(isOn: false, ruleText(isOn: false, more: ""))) }
            await page.switchPolicy("x1", .switchOn, try scene.session)
            #expect(scene.writes.isEmpty && page.question == nil)
            #expect(page.notice.map { text($0.title) } == "“web” is on, but it has changed")
            #expect(page.notice?.sentences.map(text) == ["Someone else has already switched it, and changed something in it.", different, "Ports: All ports"])
        }
    }

    /// The answer got lost, and so did the look after it. Nobody knows whether it was switched off before it went.
    @Test func aLostSwitchOfAPolicyThatIsGoneStaysUnknown() async throws {
        let scene = try await PolicyScene()
        let page = try scene.page()
        await page.switchPolicy("x1", .switchOff, try scene.session)
        scene.server.fail(put, URLError(.networkConnectionLost))
        scene.server.fail(one, URLError(.timedOut), after: put)
        scene.server.answer(PolicyScene.list, 200, "[]", onceSent: put)
        await (try #require(page.question)).perform()
        #expect(page.notice.map { text($0.title) } == "Result unknown for “web”")
        #expect(page.notice?.sentences.map(text) == ["Carnelian does not find it on the server any more. Someone may have deleted it."])
    }

    /// The server can refuse and do it all the same.
    @Test func aRefusedSwitchIsLookedAtFirst() async throws {
        for (list, title, quote) in [
            ("[\(fullPolicyText())]", "“web” was not switched off", "“no”"), ("[\(off)]", nil, nil), (nil, "Result unknown for “web”", nil),
        ] as [(String?, String?, String?)] {
            let scene = try await PolicyScene()
            let page = try scene.page()
            await page.switchPolicy("x1", .switchOff, try scene.session)
            scene.server.answer(put, 422, #"{"message":"no"}"#)
            scene.server.answer(PolicyScene.list, list == nil ? 500 : 200, list ?? "{}", onceSent: put)
            await (try #require(page.question)).perform()
            #expect(page.notice.map { text($0.title) } == title)
            #expect(page.notice?.quote == quote)
        }
    }

    @Test func whatWasNotSentSaysWhy() async throws {
        for (status, body, words) in [
            (403, "{}", "Your NetBird user is not allowed to do this. Ask an Admin of your network."), (200, "{}", "Carnelian could not check the policy, so it changed nothing. Try again."),
            (404, "{}", "The server did not find the policy, although it is still in the list. Try again."),
        ] {
            let scene = try await PolicyScene(off)
            let page = try scene.page()
            scene.server.answer(one, status, body)
            await page.switchPolicy("x1", .switchOn, try scene.session)
            #expect(scene.writes.isEmpty)
            #expect(page.notice.map { text($0.title) } == "“web” was not switched on")
            #expect(page.notice?.sentences.map(text) == [words])
            // A newer list ends it.
            await page.refresh()
            #expect(page.notice == nil)
        }
    }

    // MARK: Deleting

    @Test func deletingAsks() async throws {
        let scene = try await PolicyScene()
        let page = try scene.page()
        await page.askToDelete("x1", try scene.session)
        #expect(scene.writes.isEmpty)
        let question = try #require(page.question)
        #expect(text(question.title) == "Delete the policy “web”?")
        #expect(try words(page) == [
            "This policy no longer allows access between its two sides. Other policies may still allow it.", "Sources: servers. This includes: 1 peer.", "Destinations: lab. This includes: 1 peer.", "This cannot be undone.",
        ])
        scene.server.answer(delete)
        scene.server.answer(PolicyScene.list, 200, "[]", onceSent: delete)
        await question.perform()
        #expect(scene.writes == [delete])
        #expect(page.deletedIDs == ["x1"] && page.policy("x1") == nil)
    }

    @Test func deletingOneThatIsOffChangesNoTraffic() async throws {
        let scene = try await PolicyScene(off)
        let page = try scene.page(own: nas)
        await page.askToDelete("x1", try scene.session)
        #expect(try words(page) == ["This policy is off, so deleting it changes nothing for the traffic.", "This cannot be undone."])
        #expect(try #require(page.question).selfLockout == nil)
    }

    /// "Off" from an old list proves nothing.
    @Test func anOldListDoesNotPromiseThatNothingChanges() async throws {
        let scene = try await PolicyScene(off)
        let page = try scene.page(own: nas)
        scene.server.answer(PolicyScene.list, 500)
        await page.askToDelete("x1", try scene.session)
        #expect(try words(page) == [
            "This policy no longer allows access between its two sides. Other policies may still allow it.", "Sources: servers. This includes: 1 peer.", "Destinations: lab. This includes: 1 peer.", outdated, "This cannot be undone.",
        ])
        #expect(page.question?.selfLockout.map(text) == lockout)
    }

    @Test func aPolicyThatChangedMeanwhileIsNotDeletedUnasked() async throws {
        for (before, now, line, effect) in [
            (off, fullPolicyText(), "State: On", "This policy no longer allows access between its two sides. Other policies may still allow it."),
            (fullPolicyText(), drop(isOn: true), "Effect: Blocks", "This policy blocks traffic. Without it, traffic that it blocked may be allowed."),
        ] {
            let scene = try await PolicyScene(before)
            let page = try scene.page()
            await page.askToDelete("x1", try scene.session)
            let first = try #require(page.question)
            scene.show(now)
            await first.perform()
            #expect(scene.writes.isEmpty)
            let second = try #require(page.question)
            #expect(second.id != first.id)
            #expect(try words(page).prefix(4) == [notDeleted, different, line, effect])
            scene.server.answer(PolicyScene.list, 200, "[]", onceSent: delete)
            scene.server.answer(delete)
            await second.perform()
            #expect(scene.writes == [delete] && page.deletedIDs == ["x1"])
        }
        // The second rule is as good as the first.
        let scene = try await PolicyScene(fullPolicyText(ruleText(), ruleText()))
        let page = try scene.page()
        await page.askToDelete("x1", try scene.session)
        scene.show(fullPolicyText(ruleText(), ruleText(action: "drop")))
        await (try #require(page.question)).perform()
        #expect(scene.writes.isEmpty)
        #expect(try words(page).prefix(4) == [notDeleted, different, "One or more of its rules have changed.", "This policy no longer allows access between its two sides. Other policies may still allow it."])
    }

    @Test func whatCannotBeCheckedIsNotDeleted() async throws {
        for (status, list, isGone, words) in [
            (500, "[\(fullPolicyText())]", false, unchecked), (200, "[\(fullPolicyText())]", false, unchecked), (404, "[]", true, nil), (404, "{}", false, unchecked),
            (404, "[\(fullPolicyText())]", false, "The server did not find the policy, although it is still in the list. Try again."),
        ] as [(Int, String, Bool, String?)] {
            let scene = try await PolicyScene()
            let page = try scene.page()
            await page.askToDelete("x1", try scene.session)
            scene.server.answer(one, status, "{}")
            scene.server.answer(PolicyScene.list, 200, list)
            await (try #require(page.question)).perform()
            #expect(scene.writes.isEmpty)
            #expect(page.deletedIDs.contains("x1") == isGone)
            #expect(page.notice.map { text($0.title) } == (isGone ? nil : "“web” was not deleted"))
            #expect(page.notice?.sentences.map(text) == words.map { [$0] })
        }
    }

    /// Only a deletion that the server confirmed is the user's own.
    @Test func whoDeletedItIsOnlySaidWhenItIsKnown() async throws {
        let mine = "You have deleted it.", gone = "It is no longer on the server."
        for (look, status, words) in [(200, 200, mine), (404, 200, gone), (200, 404, gone), (200, 500, gone)] {
            let scene = try await PolicyScene()
            let page = try scene.page()
            await page.askToDelete("x1", try scene.session)
            if look == 404 {
                scene.server.answer(one, 404)
                scene.server.answer(PolicyScene.list, 200, "[]")
            }
            scene.server.answer(delete, status)
            scene.server.answer(PolicyScene.list, 200, "[]", onceSent: delete)
            await (try #require(page.question)).perform()
            #expect(page.deletedIDs == ["x1"])
            #expect(text(PolicyView.goneText("x1", scene.policies)) == words)
        }
    }

    /// The list and the page next to it have a model each.
    @Test func thePageKnowsWhatTheListDeleted() async throws {
        let scene = try await PolicyScene()
        let list = try scene.page(), page = try scene.page()
        await list.askToDelete("x1", try scene.session)
        scene.server.answer(delete)
        scene.server.answer(PolicyScene.list, 200, "[]", onceSent: delete)
        await (try #require(list.question)).perform()
        #expect(page.deletedIDs == ["x1"])
    }

    @Test func theListDecidesWhetherItIsGone() async throws {
        for (status, list, isDeleted, title) in [
            (500, "[]", true, nil), (500, "[\(fullPolicyText())]", false, "“web” was not deleted"), (500, "[5]", false, "Result unknown for “web”"), (500, nil, false, "Result unknown for “web”"),
            (404, "[]", true, nil), (403, nil, false, "“web” was not deleted"), (502, "[\(fullPolicyText())]", false, "Result unknown for “web”"),
        ] as [(Int, String?, Bool, String?)] {
            let scene = try await PolicyScene()
            let page = try scene.page()
            await page.askToDelete("x1", try scene.session)
            scene.server.answer(delete, status)
            scene.server.answer(PolicyScene.list, list == nil ? 500 : 200, list ?? "{}", onceSent: delete)
            await (try #require(page.question)).perform()
            #expect(page.deletedIDs.contains("x1") == isDeleted)
            #expect(page.notice.map { text($0.title) } == title, "\(status) \(list ?? "no list")")
        }
    }

    // MARK: A lock in between

    enum Way: CaseIterable { case on, off, delete }

    @Test(arguments: Way.allCases, [true, false]) func noteAfterALock(_ way: Way, _ works: Bool) async throws {
        let scene = try await PolicyScene(way == .on ? off : fullPolicyText()), gate = Gate(), page = try scene.page(), session = try scene.session
        let line = way == .delete ? delete : put
        scene.server.answer(line, works ? 200 : 403, way == .on ? fullPolicyText() : off)
        if way == .off { await page.switchPolicy("x1", .switchOff, session) }
        if way == .delete { await page.askToDelete("x1", session) }
        let question = page.question
        #expect((question == nil) == (way == .on))
        gate.close()
        scene.server.hold(line, at: gate)
        let change = Task { if let question { await question.perform() } else { await page.switchPolicy("x1", .switchOn, session) } }
        await gate.waitForArrival()
        scene.peers.model.lock()
        gate.open()
        await change.value
        let note = try #require(scene.peers.app.changes.note)
        #expect(note == ConfirmedChanges.Note(change: way == .delete ? .policyDeletion : .policySwitch, isDone: works))
        #expect(text(ChangeNoteView(note: note).title) == (way == .delete ? (works ? "The policy was deleted" : "Deleting was interrupted") : works ? "The policy was switched" : "Switching was interrupted"))
        #expect(page.notice == nil && (page.question == nil) == (way == .on))
    }

    /// The page or the list was left while the change ran.
    @Test func aResultNobodySeesBecomesANote() async throws {
        for (status, comesBack) in [(200, false), (403, false), (200, true), (403, true)] {
            let scene = try await PolicyScene(off), gate = Gate(), page = try scene.page(), session = try scene.session
            page.appeared()
            scene.server.answer(put, status, fullPolicyText())
            gate.close()
            scene.server.hold(put, at: gate)
            let change = Task { await page.switchPolicy("x1", .switchOn, session) }
            await gate.waitForArrival()
            page.disappeared()
            if comesBack { page.appeared() }
            gate.open()
            await change.value
            #expect(scene.peers.app.changes.note == (comesBack ? nil : ConfirmedChanges.Note(change: .policySwitch, isDone: status == 200)))
            #expect((page.notice != nil) == (comesBack && status == 403))
        }
        // A question would come up out of nowhere.
        let scene = try await PolicyScene(off), gate = Gate(), page = try scene.page(), session = try scene.session
        page.appeared()
        scene.show(fullPolicyText(isOn: false, ruleText(isOn: false, more: "")))
        gate.close()
        scene.server.hold(one, at: gate)
        let change = Task { await page.switchPolicy("x1", .switchOn, session) }
        await gate.waitForArrival()
        page.disappeared()
        gate.open()
        await change.value
        #expect(page.question == nil)
        #expect(scene.peers.app.changes.note == ConfirmedChanges.Note(change: .policySwitch, isDone: false))
    }

    /// Two notices would say the same right after each other.
    @Test func severalRulesAreExplainedOnce() async throws {
        let text = fullPolicyText(ruleText(), ruleText())
        #expect(!PolicyView.saysLaterRules(try policy(text), try await PolicyScene(text).session))
        #expect(PolicyView.saysLaterRules(try policy(text), try await PolicyScene(text, rights: #""read":true"#).session))
        #expect(!PolicyView.saysLaterRules(try policy(), try await PolicyScene(rights: #""read":true"#).session))
    }

    // MARK: The way from a group

    @Test func aGroupNamesItsPoliciesWithAWayToEach() async throws {
        let list = try policyList(fullPolicyText(id: "x1", name: "web"), fullPolicyText(id: "x2", name: "all", ruleText(to: #""destinations":[{"id":"g-x"}]"#)), #"{"id":"x3"}"#)
        #expect(GroupUse(of: "g-lab", policies: list, setupKeys: nil, users: nil).policies.map(\.id) == ["x1"])
        #expect(GroupUse(of: "g-servers", policies: list, setupKeys: nil, users: nil).policies.map(\.id) == ["x2", "x1"])
    }
}
