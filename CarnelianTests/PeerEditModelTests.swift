import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

private let around = [groupText("All", ["p1", "p2"]), groupText("servers", ["p1"]), groupText("lab", ["p2"])]

/// The form for the peer of a `PeerScene`.
private func form(
    _ scene: PeerScene, peer text: String = peerText(), groups: [String]? = around, ownAddresses: Set<String> = [],
    reload: @escaping () async -> Peer? = { nil }
) throws -> PeerEditModel {
    PeerEditModel(
        peer: try peer(text), groups: try groups.map { try ModelList(raw: json("[\($0.joined(separator: ","))]")) },
        repository: PeerRepository(client: try scene.session.client),
        policies: try policyList(policyText("web", group: "servers"), policyText("lab", group: "lab")),
        ownAddresses: ownAddresses, reload: reload
    )
}

/// The name in the last PUT.
private func sentName(_ scene: PeerScene) throws -> JSONValue? {
    let put = try #require(scene.server.sent.last { $0.line.hasPrefix("PUT") })
    guard case .object(let body) = try json(put.body) else { return nil }
    return body["name"]
}

@Suite(.timeLimit(.minutes(1)))
struct PeerEditTests {
    @Test func editsHoldOnlyWhatWasChanged() async throws {
        let model = try form(await PeerScene())
        #expect(model.edits.isEmpty)
        #expect(!model.canSave)
        model.name = " cellar "
        model.isSSHEnabled = false
        #expect(model.edits == ["name": .string("cellar"), "ssh_enabled": .bool(false)])
        model.name = "nas "
        model.isSSHEnabled = true
        #expect(model.edits.isEmpty)
    }

    @Test func fieldsTheServerDidNotSendAreNotOffered() async throws {
        let scene = try await PeerScene()
        let some = #"{"id":"p1","name":"nas","ssh_enabled":true,"login_expiration_enabled":false,"inactivity_expiration_enabled":false}"#
        #expect(try form(scene, peer: some).fields == [.name, .ssh, .loginExpiration, .inactivityExpiration])
        // Saving it would reset what is missing.
        #expect(try form(scene, peer: #"{"id":"p1","name":"nas","ip":"100.64.0.1"}"#).fields.isEmpty)
    }

    @Test func whatTheServerCouldOnlyRefuseIsNotSent() async throws {
        let model = try form(await PeerScene())
        model.name = " "
        model.ip = "100.64.0"
        model.ipv6 = "100.64.0.1"
        #expect(model.invalid == [.name, .ip, .ipv6])
        #expect(!model.canSave)
        (model.name, model.ip, model.ipv6) = ("cellar", " 100.64.0.9 ", "fd00::9")
        #expect(model.invalid.isEmpty)
        #expect(model.canSave)
    }

    @Test func savingSendsTheChangeAndLoadsAgain() async throws {
        let scene = try await PeerScene()
        var reloads = 0
        let model = try form(scene, reload: { reloads += 1; return try? peer(peerText(name: "cellar")) })
        scene.server.answer("PUT /api/peers/p1", 200, peerText(name: "cellar"))
        model.name = "cellar"
        await model.save()
        #expect(scene.writes == ["PUT /api/peers/p1"])
        #expect(try sentName(scene) == .string("cellar"))
        #expect(model.report?.isEmpty == true)
        #expect(reloads == 1)
        // The form is done, a late tap changes nothing.
        await model.save()
        #expect(scene.writes.count == 1)
    }

    @Test func aRefusalKeepsTheForm() async throws {
        let scene = try await PeerScene()
        let model = try form(scene)
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"name is taken"}"#)
        model.name = "cellar"
        await model.save()
        #expect(model.problem == .error(.rejected(message: "name is taken")))
        #expect(model.report == nil)
        #expect(model.name == "cellar")
        #expect(model.canSave)
    }

    /// The server's name is not the user's edit, however odd it looks.
    @Test func spacesInTheServersNameAreNoEdit() async throws {
        let model = try form(await PeerScene(), peer: peerText(name: " nas "))
        #expect(!model.hasChanges)
        model.isSSHEnabled = false
        #expect(model.edits == ["ssh_enabled": .bool(false)])
        model.name = " cellar "
        #expect(model.edits["name"] == .string("cellar"))
    }

    @Test func anEmptyAddressIsNeverSent() async throws {
        let scene = try await PeerScene()
        scene.server.answer("PUT /api/peers/p1", 200, peerText())
        let model = try form(scene)
        model.ipv6 = ""
        #expect(model.invalid == [.ipv6])
        await model.save()
        #expect(scene.writes.isEmpty)
        #expect(try !form(scene, peer: peerText(ipv6: "")).hasChanges)
    }

    // MARK: Refusals

    /// Measured on 0.86.0: a PUT that is refused for another field still changes the address.
    @Test func aRefusalThatTookTheAddressSaysSo() async throws {
        let scene = try await PeerScene()
        var reloads = 0
        let model = try form(scene, reload: { reloads += 1; return try? peer(peerText(ip: "100.64.0.9")) })
        scene.server.answer("PUT /api/peers/p1", 412, #"{"message":"no user"}"#)
        model.ip = "100.64.0.9"
        model.name = "cellar"
        await model.save()
        #expect(reloads == 1)
        #expect(model.problem == .onlyAddressSaved(["100.64.0.9"], .rejected(message: "no user")))
        #expect(model.report == nil)
        // The address is done, the rest is still to do.
        #expect(model.edits == ["name": .string("cellar")])
        #expect(scene.writes.count == 1)
    }

    /// The server writes an address its own way.
    @Test func aSavedAddressCanLookDifferent() async throws {
        let scene = try await PeerScene()
        let model = try form(scene, reload: { try? peer(peerText(ipv6: "fd00::9")) })
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"taken"}"#)
        model.ip = "100.64.0.9"
        model.ipv6 = "FD00:0::9"
        await model.save()
        #expect(model.problem == .onlyAddressSaved(["fd00::9"], .rejected(message: "taken")))
        #expect(model.edits == ["ip": .string("100.64.0.9")])
    }

    @Test func aRefusalWithoutAReloadDoesNotSayNothingWasSaved() async throws {
        let scene = try await PeerScene()
        let model = try form(scene)
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"no"}"#)
        model.ipv6 = "fd00::9"
        await model.save()
        #expect(model.problem == .addressUnknown(.rejected(message: "no")))
        #expect(model.canSave)
    }

    @Test func aRefusedAddressWasNotSaved() async throws {
        let scene = try await PeerScene()
        // Somebody else renamed it meanwhile. That must stay a conflict and not count as seen.
        let model = try form(scene, reload: { try? peer(peerText(name: "attic")) })
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"taken"}"#)
        model.ip = "100.64.0.9"
        await model.save()
        #expect(model.problem == .error(.rejected(message: "taken")))
        #expect(model.edits == ["ip": .string("100.64.0.9")])
        #expect(model.original.name == "nas")
    }

    /// The request never left, so there is nothing to look up.
    @Test func withoutAnAnswerFromTheServerNothingIsLoadedAgain() async throws {
        let scene = try await PeerScene()
        var reloads = 0
        let model = try form(scene, reload: { reloads += 1; return nil })
        scene.server.fail("GET /api/peers/p1", URLError(.cannotConnectToHost))
        model.ip = "100.64.0.9"
        await model.save()
        #expect(model.problem == .error(.unreachable))
        #expect(reloads == 0)
    }

    // MARK: Questions

    @Test func renamingDoesNotAsk() async throws {
        let model = try form(await PeerScene())
        model.name = "cellar"
        #expect(model.warning() == nil)
        model.isLoginExpirationEnabled = false
        #expect(model.warning() == nil)
        model.setMembership(in: try #require(model.groups.first { $0.name == "lab" }), true)
        #expect(model.warning() == nil)
    }

    enum Risk: CaseIterable { case ip, ipv6, ssh, group }

    @Test(arguments: Risk.allCases) func riskyEditsAsk(_ risk: Risk) async throws {
        let model = try form(await PeerScene())
        switch risk {
        case .ip: model.ip = "100.64.0.9"
        case .ipv6: model.ipv6 = "fd00::9"
        case .ssh: model.isSSHEnabled = false
        case .group: model.setMembership(in: try #require(model.groups.first { $0.name == "servers" }), false)
        }
        let warning = try #require(model.warning())
        let says = text(warning.consequence)
        switch risk {
        case .ip: #expect(says.contains("from 100.64.0.1 to 100.64.0.9"))
        case .ipv6: #expect(says.contains("from fd00::1 to fd00::9"))
        case .ssh: #expect(says.contains("SSH"))
        case .group:
            #expect(says.contains("It leaves 1 group: servers."))
            #expect(says.contains("1 policy applies to the groups it leaves: web. Other policies may still allow access."))
        }
        #expect(warning.selfLockout == nil)
        #expect(model.warning()?.id != warning.id)
    }

    @Test func aFirstAddressHasNoOldOne() async throws {
        let model = try form(await PeerScene(), peer: peerText(ipv6: ""))
        model.ipv6 = "fd00::9"
        let says = text(try #require(model.warning()).consequence)
        #expect(says == "The peer gets the address fd00::9.")
    }

    @Test func switchingSSHOnDoesNotAsk() async throws {
        let model = try form(await PeerScene(), peer: peerText(ssh: false))
        model.isSSHEnabled = true
        #expect(model.hasChanges)
        #expect(model.warning() == nil)
    }

    @Test func severalRisksAreOneQuestion() async throws {
        let model = try form(await PeerScene())
        model.ip = "100.64.0.9"
        model.isSSHEnabled = false
        let says = text(try #require(model.warning()).consequence)
        #expect(says.contains("100.64.0.9"))
        #expect(says.contains("SSH"))
    }

    /// Names come from the server and must not count as a format.
    @Test func aNameWithPercentSignsStaysAsItIs() async throws {
        let model = try form(await PeerScene(), peer: peerText(name: "100%@ %d **x**"))
        model.isSSHEnabled = false
        #expect(text(try #require(model.warning()).title) == "Save the changes to 100%@ %d **x**?")
        #expect(text(.init(paragraphs: ["\("100%@ %lld")", "b"])) == "100%@ %lld\n\nb")
    }

    /// Losing the address or a group can cut the way to the server, SSH cannot.
    @Test func thisDeviceIsWarnedBeforeItLosesItsWay() async throws {
        let scene = try await PeerScene()
        func model() throws -> PeerEditModel { try form(scene, ownAddresses: ["100.64.0.1"]) }
        let address = try model()
        address.ip = "100.64.0.9"
        #expect(try text(#require(address.warning()?.selfLockout)).contains("may"))
        let group = try model()
        group.setMembership(in: try #require(group.groups.first { $0.name == "servers" }), false)
        #expect(group.warning()?.selfLockout != nil)
        let ssh = try model()
        ssh.isSSHEnabled = false
        #expect(try #require(ssh.warning()).selfLockout == nil)
    }

    // MARK: Conflicts

    @Test func conflictShowsBothValues() async throws {
        let scene = try await PeerScene()
        scene.show(peerText(name: "attic"))
        let model = try form(scene)
        model.name = "cellar"
        await model.save()
        #expect(model.conflicts == [FieldConflict(field: "name", mine: .string("cellar"), theirs: .string("attic"))])
        #expect(scene.writes.isEmpty)
        #expect(model.report == nil)
        #expect(!model.canSave)
    }

    @Test func keepingTheOwnValueSavesOnlyAfterTheUserSaysSo() async throws {
        let scene = try await PeerScene()
        scene.show(peerText(name: "attic"))
        scene.server.answer("PUT /api/peers/p1", 200, peerText(name: "cellar"))
        let model = try form(scene)
        model.name = "cellar"
        await model.save()
        model.choices["name"] = .mine
        #expect(model.canSave)
        #expect(scene.writes.isEmpty)
        model.resolve()
        await model.save()
        #expect(scene.writes == ["PUT /api/peers/p1"])
        #expect(try sentName(scene) == .string("cellar"))
        #expect(model.report != nil)
    }

    @Test func aThirdChangeIsAConflictAgain() async throws {
        let scene = try await PeerScene()
        scene.show(peerText(name: "attic"))
        let model = try form(scene)
        model.name = "cellar"
        await model.save()
        model.choices["name"] = .mine
        model.resolve()
        scene.show(peerText(name: "roof"))
        await model.save()
        #expect(model.conflicts.map(\.theirs) == [.string("roof")])
        #expect(scene.writes.isEmpty)
    }

    @Test func takingTheirValueDropsTheOwnOne() async throws {
        let scene = try await PeerScene()
        scene.show(peerText(name: "attic", ssh: true))
        scene.server.answer("PUT /api/peers/p1", 200, peerText(name: "attic", ssh: false))
        let model = try form(scene)
        model.name = "cellar"
        model.isSSHEnabled = false
        await model.save()
        model.choices["name"] = .theirs
        model.resolve()
        #expect(model.name == "attic")
        #expect(model.edits == ["ssh_enabled": .bool(false)])
        await model.save()
        #expect(scene.server.sent.last?.body.contains("attic") == true)
    }

    /// The server left the address out. Taking that over must not send an empty one.
    @Test func takingAMissingValueSendsNothing() async throws {
        let scene = try await PeerScene()
        scene.show(peerText(ipv6: nil))
        scene.server.answer("PUT /api/peers/p1", 200, peerText(ipv6: nil))
        let model = try form(scene)
        model.ipv6 = "fd00::9"
        await model.save()
        #expect(model.conflicts.map(\.theirs) == [nil])
        model.choices["ipv6"] = .theirs
        model.resolve()
        #expect(model.edits.isEmpty)
        #expect(model.invalid.isEmpty)
        await model.save()
        #expect(scene.writes.isEmpty)
    }

    /// Nothing is left to send, and the page shows what the other one saved.
    @Test func takingEverythingFromTheServerEndsTheForm() async throws {
        let scene = try await PeerScene()
        scene.show(peerText(name: "attic"))
        let model = try form(scene, reload: { try? peer(peerText(name: "attic")) })
        model.name = "cellar"
        await model.save()
        model.choices["name"] = .theirs
        model.resolve()
        #expect(!model.hasChanges)
        await model.save()
        #expect(scene.writes.isEmpty)
        #expect(model.report?.isEmpty == true)
    }

    // MARK: Lost answers

    @Test func aLostAnswerIsNotSentAgain() async throws {
        let scene = try await PeerScene()
        scene.server.fail("PUT /api/peers/p1", URLError(.networkConnectionLost))
        let model = try form(scene, reload: { try? peer() })
        model.name = "cellar"
        model.setMembership(in: try #require(model.groups.first { $0.name == "lab" }), true)
        await model.save()
        #expect(scene.writes == ["PUT /api/peers/p1"])
        let report = try #require(model.report)
        #expect(report.isUnknown)
        #expect(report.sentences.map(text).first == text(ErrorText(.outcomeUnknown).advice))
        #expect(report.notJoined == ["lab"])
    }

    /// "This is what the server has now" would be wrong then.
    @Test func withoutAReloadTheTextDoesNotPromiseCurrentData() async throws {
        let scene = try await PeerScene()
        scene.server.fail("PUT /api/peers/p1", URLError(.networkConnectionLost))
        let model = try form(scene)
        model.name = "cellar"
        await model.save()
        let says = try #require(model.report).sentences.map(text)
        #expect(!says.contains(text(ErrorText(.outcomeUnknown).advice)))
        #expect(says.last?.contains("old values") == true)
    }

    /// Ruling 30.
    @Test func aConfirmedChangeFinishesAfterALock() async throws {
        let scene = try await PeerScene()
        let (page, store) = try await scene.page()
        await page.edit()
        let model = try #require(page.editing)
        scene.server.answer("PUT /api/peers/p1", 200, peerText(ssh: false))
        scene.server.answer("GET /api/groups/g-servers", 200, groupText("servers", ["p1"]))
        scene.server.answer("PUT /api/groups/g-servers", 200, groupText("servers", []))
        model.isSSHEnabled = false
        model.setMembership(in: try #require(model.groups.first { $0.name == "servers" }), false)
        let gate = Gate()
        gate.close()
        scene.server.hold("GET /api/peers/p1", at: gate)
        let warning = try #require(model.warning())
        let run = try #require(warning.run.start(warning.perform) {})
        await gate.waitForArrival()
        scene.model.lock()
        let reads = scene.server.lines.count { $0 == "GET /api/peers" }
        gate.open()
        await run.value
        #expect(scene.writes == ["PUT /api/peers/p1", "PUT /api/groups/g-servers"])
        #expect(scene.server.lines.count { $0 == "GET /api/peers" } == reads)
        #expect(store.problem == nil)
        #expect(model.report?.isReloaded == false)
    }

    // MARK: Groups

    @Test func allCannotBeLeft() async throws {
        let model = try form(await PeerScene())
        model.setMembership(in: try #require(model.groups.first { $0.isAll }), false)
        #expect(!model.hasChanges)
        #expect(model.groupIDs == ["g-All", "g-servers"])
    }

    @Test(arguments: [
        [groupText("servers", ["p1"]), groupText("lab", ["p2"], count: 2)], [groupText("servers", ["p1"]), "5"], nil,
    ])
    func groupsThatAreNotCertainCannotBeChanged(_ groups: [String]?) async throws {
        let model = try form(await PeerScene(), groups: groups)
        #expect(model.groupsBefore == nil)
        if let group = model.groups.first { model.setMembership(in: group, false) }
        #expect(!model.hasChanges)
    }

    private func change(_ scene: PeerScene, now: String?) async throws -> PeerSaveReport {
        let model = try form(scene, reload: { now.flatMap { try? peer($0) } })
        model.setMembership(in: try #require(model.groups.first { $0.name == "lab" }), true)
        model.setMembership(in: try #require(model.groups.first { $0.name == "servers" }), false)
        await model.save()
        return try #require(model.report)
    }

    /// No join, so no leave either: the peer stays where it was.
    @Test func partialGroupChangeNamesTheFailedGroups() async throws {
        let scene = try await PeerScene()
        scene.server.answer("GET /api/groups/g-lab", 200, groupText("lab", ["p2"]))
        scene.server.answer("PUT /api/groups/g-lab", 403)
        let report = try await change(scene, now: peerText())
        #expect(report.notJoined == ["lab"])
        #expect(report.stillIn == ["servers"])
        #expect(report.stoppedBy == nil)
        let says = report.sentences.map(text)
        #expect(says.contains("This peer did not join: lab."))
        #expect(says.contains { $0.hasPrefix("It stays in: servers.") })
        #expect(scene.writes == ["PUT /api/groups/g-lab"])
    }

    @Test func aFailedLeaveIsNamed() async throws {
        let scene = try await PeerScene()
        scene.server.answer("GET /api/groups/g-lab", 200, groupText("lab", ["p2"]))
        scene.server.answer("PUT /api/groups/g-lab", 200, groupText("lab", ["p1", "p2"]))
        scene.server.answer("GET /api/groups/g-servers", 200, groupText("servers", ["p1"]))
        scene.server.answer("PUT /api/groups/g-servers", 500)
        let report = try await change(scene, now: peerText(groups: ["All", "servers", "lab"]))
        #expect(report.sentences.map(text) == ["This peer is still in: servers."])
    }

    /// The PUT may have worked. "Still in" or "did not join" would be a guess.
    @Test(arguments: [true, false]) func aLostGroupAnswerIsNoFact(_ joins: Bool) async throws {
        let scene = try await PeerScene()
        let name = joins ? "lab" : "servers"
        let line = "/api/groups/g-\(name)"
        // The look afterwards fails as well.
        scene.server.answer("GET \(line)", 200, groupText(name, joins ? ["p2"] : ["p1"]))
        // A proxy that lost the server. A dropped connection would not stop at the gate.
        scene.server.answer("PUT \(line)", 502)
        let gate = Gate()
        gate.close()
        scene.server.hold("PUT \(line)", at: gate)
        let model = try form(scene)
        model.setMembership(in: try #require(model.groups.first { $0.name == name }), joins)
        let save = Task { await model.save() }
        await gate.waitForArrival()
        scene.server.answer("GET \(line)", 500)
        gate.open()
        await save.value
        let report = try #require(model.report)
        #expect(report.unknownGroups == [name])
        #expect(report.notJoined.isEmpty)
        #expect(report.stillIn.isEmpty)
        #expect(!report.isEmpty)
        #expect(text(report.title) == "Result unknown")
        #expect(report.sentences.map(text).first == "The connection dropped before the server answered. The change to these groups may have worked or not: \(name).")
    }

    @Test func groupsThatCouldNotBeLoadedComeWithTheReason() async throws {
        let scene = try await PeerScene()
        scene.server.answer("GET /api/groups", 502)
        let (page, _) = try await scene.page()
        await page.edit()
        #expect(page.editing?.groupsProblem == .serverFailure(status: 502))
    }

    @Test func theReasonForStoppingIsNamed() async throws {
        let scene = try await PeerScene()
        scene.server.fail("GET /api/groups/g-lab", URLError(.cannotConnectToHost))
        let report = try await change(scene, now: nil)
        #expect(report.stoppedBy == .unreachable)
        #expect(report.sentences.map(text).contains(text(ErrorText(.unreachable).advice)))
        #expect(report.sentences.map(text).last?.contains("old values") == true)
    }

    /// The answer got lost, but the server did it. Only what it has now counts.
    @Test func aGroupThatChangedAfterAllIsNotAFailure() async throws {
        let scene = try await PeerScene()
        scene.server.answer("GET /api/groups/g-lab", 200, groupText("lab", ["p2"]))
        scene.server.fail("PUT /api/groups/g-lab", URLError(.networkConnectionLost))
        let report = try await change(scene, now: peerText(groups: ["All", "lab"]))
        #expect(report.isEmpty)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct PeerDeleteTests {
    private func question(_ scene: PeerScene, ownAddresses: Set<String> = []) async throws -> (ChangeWarning, PeerDetailModel, PeerStore) {
        let (page, store) = try await scene.page(ownAddresses: ownAddresses)
        return (try #require(await page.deleteWarning()), page, store)
    }

    @Test func deleteNamesWhatIsAttached() async throws {
        let scene = try await PeerScene()
        scene.server.answer("GET /api/policies", 200, "[\(policyText("web", group: "servers")),\(policyText("any", group: "All")),\(policyText("lab", group: "lab"))]")
        let (warning, _, _) = try await question(scene)
        let says = text(warning.consequence)
        #expect(says.contains("It is in 2 groups: All, servers."))
        #expect(says.contains("2 policies include this peer: any, web."))
        // It is out of the network then, whatever the policies say.
        #expect(!says.contains("may still allow access"))
        #expect(!says.contains("could not"))
        #expect(warning.selfLockout == nil)
        #expect(scene.writes.isEmpty)
    }

    @Test func withoutAnyGroupThereIsNoSentenceAboutThem() async throws {
        let scene = try await PeerScene()
        scene.server.answer("GET /api/groups", 200, "[\(groupText("lab", ["p2"]))]")
        #expect(!text(try await question(scene).0.consequence).contains("0 groups"))
    }

    /// The same group can be in both numbers.
    @Test func unreadableGroupsAreNotAddedUp() async throws {
        let scene = try await PeerScene()
        scene.server.answer("GET /api/groups", 200, "[\(groupText("servers", ["p1"], count: 3)),5]")
        scene.server.answer("GET /api/policies", 500)
        let says = text(try await question(scene).0.consequence)
        #expect(says.contains("It is in 1 group: servers."))
        #expect(says.contains("could not read all members of 2 groups"))
        #expect(says.contains("could not read the policies"))
    }

    @Test func withoutTheGroupsTheQuestionSaysSo() async throws {
        let scene = try await PeerScene()
        scene.server.answer("GET /api/groups", 403)
        #expect(text(try await question(scene).0.consequence).contains("could not read the groups"))
    }

    @Test func thisDeviceGetsALockoutHint() async throws {
        for address in ["100.64.0.1", try #require(DeviceAddresses.normalized("fd00::1"))] {
            let (warning, _, _) = try await question(PeerScene(), ownAddresses: [address])
            #expect(try text(#require(warning.selfLockout)).contains("may"))
        }
        #expect(try await question(PeerScene(), ownAddresses: ["100.64.0.10"]).0.selfLockout == nil)
    }

    @Test func manyNamesAreCut() {
        #expect(PeerQuestions.names(["c", "b", "a"]) == "a, b, c")
        #expect(PeerQuestions.names((1...9).map(String.init)) == "1, 2, 3, 4, 5, …")
    }

    /// Even if the list cannot be loaded, or an older answer still has the peer.
    @Test func aDeletedPeerLeavesTheList() async throws {
        let scene = try await PeerScene()
        scene.server.answer("DELETE /api/peers/p1")
        let (warning, page, store) = try await question(scene)
        #expect(!page.isDeleted)
        await warning.perform()
        #expect(page.isDeleted)
        #expect(page.peer == nil)
        #expect(scene.server.lines.count { $0 == "GET /api/peers" } == 2)
        #expect(store.list?.items.isEmpty == true)

        scene.server.answer("GET /api/peers", 500)
        await store.load()
        #expect(store.list?.items.isEmpty == true)
    }

    @Test func aRefusedDeletionKeepsThePeer() async throws {
        let scene = try await PeerScene()
        scene.server.answer("DELETE /api/peers/p1", 403)
        let (warning, page, _) = try await question(scene)
        await warning.perform()
        #expect(!page.isDeleted)
        #expect(page.deleteProblem == .forbidden)
        #expect(page.peer != nil)
    }

    @Test(arguments: [true, false]) func aLostAnswerIsDecidedByTheList(_ isGone: Bool) async throws {
        let scene = try await PeerScene()
        scene.server.fail("DELETE /api/peers/p1", URLError(.networkConnectionLost))
        let (warning, page, _) = try await question(scene)
        if isGone { scene.show() }
        await warning.perform()
        #expect(page.isDeleted == isGone)
        #expect(page.report == (isGone ? nil : PeerSaveReport(isReloaded: true, isUnknown: true)))
        #expect(scene.writes == ["DELETE /api/peers/p1"])
    }

    @Test func aPeerThatIsGoneAlreadyCountsAsDeleted() async throws {
        let scene = try await PeerScene()
        scene.server.answer("DELETE /api/peers/p1", 404)
        let (warning, page, _) = try await question(scene)
        scene.show()
        await warning.perform()
        #expect(page.isDeleted)
    }

    @Test func nobodyIsAskedAfterTheSession() async throws {
        let scene = try await PeerScene()
        let (page, _) = try await scene.page()
        let gate = Gate()
        gate.close()
        scene.server.hold("GET /api/groups", at: gate)
        let question = Task { await page.deleteWarning() }
        await gate.waitForArrival()
        scene.model.lock()
        gate.open()
        #expect(await question.value == nil)
        await page.edit()
        #expect(page.editing == nil)
        #expect(!page.isPreparing)
    }

    @Test func readOnlyModeStopsAnOpenQuestion() async throws {
        let scene = try await PeerScene()
        let (warning, page, _) = try await question(scene)
        try scene.model.setReadOnly(true, for: scene.home)
        await warning.perform()
        #expect(page.deleteProblem == .readOnly)
        #expect(scene.writes.isEmpty)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct PeerPageTests {
    @Test func reachablePeersAreLoadedOnlyWhenAsked() async throws {
        let scene = try await PeerScene()
        let line = "GET /api/peers/p1/accessible-peers"
        scene.server.answer(line, 200, "[\(peerText("p2", name: "router"))]")
        let (page, _) = try await scene.page()
        await page.refresh()
        #expect(!scene.server.lines.contains(line))
        await page.loadReachable()
        #expect(page.reachable?.items.map(\.id) == ["p2"])
        scene.server.answer(line, 500)
        await page.loadReachable()
        #expect(page.reachableProblem == .serverFailure(status: 500))
    }

    @Test func theUserHasAName() async throws {
        let scene = try await PeerScene()
        scene.show(peerText(more: #","user_id":"u1""#))
        scene.server.answer("GET /api/users", 200, #"[{"id":"u1","name":"Kim"}]"#)
        let (page, _) = try await scene.page()
        await page.loadUserName()
        #expect(page.userName == "Kim")
    }

    @Test func whatTheUserMayNotReadIsNotAsked() async throws {
        let scene = try await PeerScene(user: #"{"id":"user-one","permissions":{"modules":{"peers":{"read":true,"update":true,"delete":true}}}}"#)
        scene.show(peerText(more: #","user_id":"u1""#))
        let (page, _) = try await scene.page()
        await page.loadUserName()
        #expect(await page.deleteWarning() != nil)
        await page.edit()
        #expect(page.editing != nil)
        #expect(Set(scene.server.lines) == ["GET /api/users/current", "GET /api/peers"])
    }

    /// The notice stays until the data is current.
    @Test func aRefreshClearsTheNotice() async throws {
        let scene = try await PeerScene()
        let (page, _) = try await scene.page()
        await page.edit()
        let form = try #require(page.editing)
        scene.server.fail("PUT /api/peers/p1", URLError(.networkConnectionLost))
        form.name = "cellar"
        await form.save()
        page.finishEditing()
        #expect(page.editing == nil)
        #expect(page.report?.isUnknown == true)
        #expect(page.report?.isReloaded == true)
        scene.server.answer("GET /api/peers", 500)
        await page.refresh()
        #expect(page.report != nil)
        scene.show(peerText())
        await page.refresh()
        #expect(page.report == nil)
    }

    /// A notice about old values, after a save whose reload failed.
    private func pageWithANotice(_ scene: PeerScene) async throws -> (PeerDetailModel, PeerStore) {
        let (page, store) = try await scene.page()
        await page.edit()
        let form = try #require(page.editing)
        scene.server.fail("PUT /api/peers/p1", URLError(.networkConnectionLost))
        scene.server.answer("GET /api/peers", 500)
        form.name = "cellar"
        await form.save()
        page.finishEditing()
        #expect(page.report?.isReloaded == false)
        return (page, store)
    }

    /// Opening the form brings no new values.
    @Test func openingTheFormKeepsTheNotice() async throws {
        let scene = try await PeerScene()
        let (page, _) = try await pageWithANotice(scene)
        await page.edit()
        #expect(page.editing != nil)
        #expect(page.report != nil)
        #expect(await page.deleteWarning() != nil)
        #expect(page.report != nil)
    }

    /// On the iPad the list next to the page can load, too.
    @Test func aReloadOfTheListClearsTheNotice() async throws {
        let scene = try await PeerScene()
        let (page, store) = try await pageWithANotice(scene)
        await store.load()
        #expect(page.report != nil)
        scene.show(peerText())
        await store.load()
        #expect(page.report == nil)
    }

    @Test func aRefreshClearsTheFailedDeletion() async throws {
        let scene = try await PeerScene()
        scene.server.answer("DELETE /api/peers/p1", 403)
        let (page, _) = try await scene.page()
        await (try #require(await page.deleteWarning())).perform()
        #expect(page.deleteProblem == .forbidden)
        await page.refresh()
        #expect(page.deleteProblem == nil)
    }

    private static let accessible = "GET /api/peers/p1/accessible-peers"

    enum Change: CaseIterable { case saved, unknown, addressInARefusal, unknownDeletion }

    /// What a peer can reach may be different after any change.
    @Test(arguments: Change.allCases) func aChangeClearsTheReachablePeers(_ change: Change) async throws {
        let scene = try await PeerScene()
        scene.server.answer(Self.accessible, 200, "[\(peerText("p2", name: "router"))]")
        let (page, _) = try await scene.page()
        #expect(page.reachableRows == [.ask])
        await page.loadReachable()
        #expect(page.reachableRows == [.peers])
        if change == .unknownDeletion {
            scene.server.fail("DELETE /api/peers/p1", URLError(.networkConnectionLost))
            await (try #require(await page.deleteWarning())).perform()
        } else {
            await page.edit()
            let form = try #require(page.editing)
            switch change {
            case .saved: scene.server.answer("PUT /api/peers/p1", 200, peerText(ssh: false))
            case .unknown: scene.server.fail("PUT /api/peers/p1", URLError(.networkConnectionLost))
            default: scene.server.answer("PUT /api/peers/p1", 412, #"{"message":"no"}"#)
            }
            if change == .addressInARefusal { form.ip = "100.64.0.9" } else { form.isSSHEnabled = false }
            await form.save()
        }
        #expect(page.reachable == nil)
        #expect(page.reachableRows == [.ask])
        // Only a tap loads them again.
        #expect(scene.server.lines.count { $0 == Self.accessible } == 1)
    }

    /// An answer from before the change must not come in after it.
    @Test func anOldAnswerDoesNotBringTheReachablePeersBack() async throws {
        let scene = try await PeerScene()
        scene.server.answer(Self.accessible, 200, "[\(peerText("p2", name: "router"))]")
        scene.server.answer("PUT /api/peers/p1", 200, peerText(ssh: false))
        let (page, _) = try await scene.page()
        await page.edit()
        let gate = Gate()
        gate.close()
        scene.server.hold(Self.accessible, at: gate)
        let load = Task { await page.loadReachable() }
        await gate.waitForArrival()
        let form = try #require(page.editing)
        form.isSSHEnabled = false
        await form.save()
        gate.open()
        await load.value
        #expect(page.reachableRows == [.ask])
    }

    @Test func aFailedRefreshOfTheReachablePeersStandsAboveTheOldOnes() async throws {
        let scene = try await PeerScene()
        scene.server.answer(Self.accessible, 200, "[\(peerText("p2", name: "router"))]")
        let (page, _) = try await scene.page()
        await page.loadReachable()
        scene.server.answer(Self.accessible, 500)
        await page.refresh()
        #expect(page.reachableRows == [.problem(.serverFailure(status: 500)), .peers])
    }
}
