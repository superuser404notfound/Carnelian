import Foundation
import NetBirdKit
import SwiftUI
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
        ownAddresses: ownAddresses, reload: { try? await reload().map { try ModelList(raw: .array([$0.raw])) } }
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
        #expect(model.problem == .rejected(message: "name is taken"))
        #expect(model.report == nil)
        #expect(model.name == "cellar")
        #expect(model.canSave)
    }

    /// The notice is at the top, and "Save" can be tapped from anywhere in the form.
    @Test(arguments: [DynamicTypeSize.large, .accessibility5]) func aFailedSaveShowsItsNotice(_ size: DynamicTypeSize) async throws {
        let scene = try await PeerScene()
        scene.server.answer("PUT /api/peers/p1", 500)
        let (page, _) = try await scene.page()
        await page.edit()
        let form = try #require(page.editing)
        form.isSSHEnabled = false
        let window = try show(PeerEditView(model: form, rights: PeerRights(try scene.session)) {}.dynamicTypeSize(size), height: 400)
        defer { window.isHidden = true }
        func fields() -> UIScrollView? { scrollView(in: window) { $0.bounds.height > 0 && $0.contentSize.height > $0.bounds.height } }
        await wait(atMost: .seconds(15)) { fields() != nil }
        // The second attempt fails the same way.
        for _ in 1...2 {
            let fields = try #require(fields())
            // A scroll that is still on its way takes the form back to the top.
            for _ in 0..<50 where fields.contentOffset.y <= 0 {
                fields.contentOffset.y = fields.contentSize.height - fields.bounds.height
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(fields.contentOffset.y > 0)
            await form.save()
            #expect(form.problem == .serverFailure(status: 500))
            await wait(atMost: .seconds(15)) { fields.contentOffset.y <= -fields.adjustedContentInset.top }
        }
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
        #expect(model.problem == .rejected(message: "no user"))
        #expect(model.saved == .only([.ip: .string("100.64.0.9")]))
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
        #expect(model.saved == .only([.ipv6: .string("fd00::9")]))
        #expect(model.edits == ["ip": .string("100.64.0.9")])
        // So a later change of it is no conflict with the way it was typed.
        #expect(model.ipv6 == "fd00::9")
        #expect(model.original.ipv6 == "fd00::9")
    }

    @Test func aRefusalWithoutAReloadDoesNotSayNothingWasSaved() async throws {
        let scene = try await PeerScene()
        let model = try form(scene)
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"no"}"#)
        model.ipv6 = "fd00::9"
        await model.save()
        #expect(model.problem == .rejected(message: "no"))
        #expect(model.saved == .unknown)
        // True as well if the address was the only change.
        #expect(text(model.saved.title) == "The change may not have been saved completely.")
        #expect(model.canSave)
    }

    @Test func aRefusedAddressWasNotSaved() async throws {
        let scene = try await PeerScene()
        // Somebody else renamed it meanwhile. That must stay a conflict and not count as seen.
        let model = try form(scene, reload: { try? peer(peerText(name: "attic")) })
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"taken"}"#)
        model.ip = "100.64.0.9"
        await model.save()
        #expect(model.problem == .rejected(message: "taken"))
        #expect(model.saved == .nothing)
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
        #expect(model.problem == .unreachable)
        #expect(reloads == 0)
    }

    /// A proxy without its server, already at the look before the change. No change was sent.
    @Test func aFailedLookBeforeTheChangeSavedNothing() async throws {
        let scene = try await PeerScene()
        let model = try form(scene)
        scene.server.answer("GET /api/peers/p1", 502)
        model.ip = "100.64.0.9"
        await model.save()
        #expect(scene.writes.isEmpty)
        #expect(model.problem == .serverFailure(status: 502))
        #expect(model.saved == .nothing)
    }

    /// A form after a refusal that nobody could look into. The server has the address or not.
    private func unsettled(_ scene: PeerScene, reload: @escaping () async -> Peer? = { nil }) async throws -> PeerEditModel {
        let model = try form(scene, reload: reload)
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"no"}"#)
        model.ip = "100.64.0.9"
        model.name = "cellar"
        await model.save()
        #expect(model.saved == .unknown)
        return model
    }

    @Test func theNextAttemptRemembersWhatMayHaveBeenSaved() async throws {
        let scene = try await PeerScene()
        let model = try await unsettled(scene)
        scene.server.fail("GET /api/peers/p1", URLError(.cannotConnectToHost))
        await model.save()
        #expect(model.problem == .unreachable)
        #expect(model.saved == .unknown)
        #expect(scene.writes.count == 1)
    }

    @Test func aConflictStillSaysWhatWasSaved() async throws {
        let scene = try await PeerScene()
        let model = try form(scene, reload: { try? peer(peerText(ip: "100.64.0.9")) })
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"no"}"#)
        model.ip = "100.64.0.9"
        model.name = "cellar"
        await model.save()
        scene.show(peerText(name: "attic", ip: "100.64.0.9"))
        await model.save()
        #expect(model.conflicts.map(\.field) == ["name"])
        #expect(model.saved == .only([.ip: .string("100.64.0.9")]))
    }

    /// What the user sent is not somebody else's change.
    @Test func aThirdAddressAfterAnUnknownOneIsNoConflict() async throws {
        let scene = try await PeerScene()
        let model = try await unsettled(scene)
        scene.show(peerText(ip: "100.64.0.9"))
        scene.server.answer("PUT /api/peers/p1", 200, peerText(name: "cellar", ip: "100.64.0.8"))
        model.ip = "100.64.0.8"
        await model.save()
        #expect(model.conflicts.isEmpty)
        #expect(scene.writes.count == 2)
        #expect(model.report != nil)
    }

    /// Going back is a change if the server has the new address. Nobody was asked about it yet.
    @Test func theOldAddressAfterAnUnknownOneIsAskedFor() async throws {
        let scene = try await PeerScene()
        let model = try await unsettled(scene)
        model.ip = "100.64.0.1"
        #expect(try !text(#require(model.warning()).consequence).contains("100.64.0"))
        scene.show(peerText(ip: "100.64.0.9"))
        let wasBusy = wasBusy(at: { model.questionCount }) { model.isSaving }
        await model.save()
        #expect(wasBusy() == false)
        #expect(scene.writes.count == 1)
        #expect(model.report == nil)
        #expect(model.saved == .only([.ip: .string("100.64.0.9")]))
        #expect(model.questionCount == 1)
        #expect(try text(#require(model.warning()).consequence).contains("from 100.64.0.9 to 100.64.0.1"))
    }

    /// Nothing was saved, but the page behind the form may be old.
    @Test(arguments: [true, false], [true, false]) func aRefusalLoadsThePageAgain(_ isGone: Bool, _ isListBack: Bool) async throws {
        let scene = try await PeerScene()
        let (page, _) = try await scene.page()
        await page.edit()
        let form = try #require(page.editing)
        if isGone { scene.server.answer("GET /api/peers/p1", 404) } else { scene.server.answer("PUT /api/peers/p1", 403) }
        scene.server.answer("GET /api/peers", isListBack ? 200 : 500, isListBack ? "[\(isGone ? peerText("p2") : peerText(name: "attic"))]" : "")
        form.isSSHEnabled = false
        await form.save()
        #expect(form.problem == (isGone ? .notFound : .forbidden))
        #expect(form.saved == .nothing)
        #expect(form.report == nil)
        #expect(form.closingReport == (isListBack ? nil : PeerSaveReport(isReloaded: false)))
        if isListBack { #expect(page.peer?.name == (isGone ? nil : "attic")) }
        // No new form may open with the old values.
        page.finishEditing()
        await page.edit()
        #expect((page.editing == nil) == (isGone || !isListBack))
    }

    /// What a fresh look has shown not to be saved is nobody's any more. The same value later is somebody else's.
    @Test func aValueThatWasNotSavedIsForgotten() async throws {
        let scene = try await PeerScene()
        var now = peerText()
        let model = try form(scene, reload: { try? peer(now) })
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"no"}"#)
        model.isSSHEnabled = false
        await model.save()
        #expect(model.saved == .nothing)
        model.isSSHEnabled = true
        model.name = "cellar"
        // Another admin switches it off now.
        now = peerText(ssh: false)
        scene.show(now)
        await model.save()
        #expect(model.saved == .nothing)
        #expect(model.edits == ["name": .string("cellar")])
        scene.server.answer("PUT /api/peers/p1", 200, peerText(name: "cellar", ssh: false))
        await model.save()
        #expect(scene.server.sent.last { $0.line.hasPrefix("PUT") }?.body.contains(#""ssh_enabled":false"#) == true)
        #expect(model.report != nil)
    }

    /// The old address alone is no change to what the form started with, but the server may have the new one.
    @Test(arguments: [true, false]) func theOldAddressAloneCanBeSavedAfterAnUnknownOne(_ isTaken: Bool) async throws {
        let scene = try await PeerScene()
        let model = try form(scene)
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"no"}"#)
        model.ip = "100.64.0.9"
        await model.save()
        #expect(model.saved == .unknown)
        model.ip = "100.64.0.1"
        #expect(!model.hasChanges)
        #expect(model.canSave)
        scene.show(peerText(ip: isTaken ? "100.64.0.9" : "100.64.0.1"))
        await model.save()
        #expect(scene.writes.count == 1)
        // Either there is something to change, and the user is asked first, or the form is done.
        #expect((model.warning() != nil) == isTaken)
        #expect((model.report != nil) == !isTaken)
        #expect(model.canSave == isTaken)
    }

    /// The first attempt was saved, the second one back to the old address too, and both times nobody could look. What
    /// saving finds out then is no news, only one more change to ask about. The form must not jump to its top for that.
    @Test func findingOutTheStateIsNoNotice() async throws {
        let scene = try await PeerScene()
        var now: Peer?
        let model = try form(scene, reload: { now })
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"no"}"#)
        model.ip = "100.64.0.9"
        model.name = "cellar"
        now = try peer(peerText(ip: "100.64.0.9"))
        await model.save()
        #expect(model.saved == .only([.ip: .string("100.64.0.9")]))
        model.ip = "100.64.0.1"
        scene.show(peerText(ip: "100.64.0.9"))
        now = nil
        await model.save()
        #expect(model.saved == .unknown)
        #expect((model.attemptCount, model.noticeCount) == (2, 2))

        model.ip = "100.64.0.9"
        scene.show(peerText())
        await model.save()
        #expect(scene.writes.count == 2)
        #expect(!model.hasNotice)
        #expect(model.edits["ip"] == .string("100.64.0.9"))
        // VoiceOver speaks all the same, or the tap would seem to do nothing.
        #expect((model.attemptCount, model.noticeCount) == (3, 2))
    }

    /// Nothing but the address is known to be saved like this, but it is not taken for granted.
    @Test func everyFieldIsComparedAfterARefusal() async throws {
        let scene = try await PeerScene()
        let model = try form(scene, reload: { try? peer(peerText(name: "cellar", ssh: false)) })
        scene.server.answer("PUT /api/peers/p1", 500)
        model.name = "cellar"
        model.isSSHEnabled = false
        model.ip = "100.64.0.9"
        await model.save()
        #expect(model.problem == .serverFailure(status: 500))
        #expect(model.edits == ["ip": .string("100.64.0.9")])
        #expect(text(model.saved.title) == "Only this was saved: cellar, SSH access: Off")
    }

    /// "Only this" would be wrong, there is nothing else.
    @Test func aRefusalThatTookEverythingEndsTheForm() async throws {
        let scene = try await PeerScene()
        let model = try form(scene, reload: { try? peer(peerText(ip: "100.64.0.9")) })
        scene.server.answer("PUT /api/peers/p1", 500)
        model.ip = "100.64.0.9"
        await model.save()
        #expect(model.problem == nil)
        #expect(model.report?.isEmpty == true)
    }

    /// After a partial save the peer has the new address and this device still the old one.
    @Test func theSecondQuestionStillKnowsThisDevice() async throws {
        let scene = try await PeerScene()
        let model = try form(scene, ownAddresses: ["100.64.0.1"], reload: { try? peer(peerText(ip: "100.64.0.9")) })
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"no"}"#)
        model.ip = "100.64.0.9"
        model.name = "cellar"
        await model.save()
        model.ip = "100.64.0.8"
        #expect(model.warning()?.selfLockout != nil)
    }

    // MARK: Questions

    /// A peer whose login does not expire yet.
    private let lasting = peerText().replacing(#""login_expiration_enabled":true"#, with: #""login_expiration_enabled":false"#)

    @Test func whatTakesNothingAwayDoesNotAsk() async throws {
        let model = try form(await PeerScene(), peer: peerText().replacing(#""inactivity_expiration_enabled":false"#, with: #""inactivity_expiration_enabled":true"#))
        model.isLoginExpirationEnabled = false
        #expect(model.warning() == nil)
        model.isInactivityExpirationEnabled = false
        #expect(model.warning() == nil)
        model.setMembership(in: try #require(model.groups.first { $0.name == "lab" }), true)
        #expect(model.warning() == nil)
        #expect(model.edits.count == 2)
    }

    /// NetBird changes the DNS name together with the name.
    @Test func renamingAsksBecauseOfTheDNSName() async throws {
        let model = try form(await PeerScene(), ownAddresses: ["100.64.0.1"])
        model.name = "cellar"
        let warning = try #require(model.warning())
        #expect(text(warning.consequence) == "The DNS name changes with the name. Whatever uses nas.example.net no longer finds this peer.")
        // The server makes the new one.
        #expect(!text(warning.consequence).contains("cellar"))
        #expect(warning.selfLockout == nil)
        model.name = "nas "
        #expect(model.warning() == nil)
    }

    @Test func withoutADNSNameTheQuestionNamesNone() async throws {
        let model = try form(await PeerScene(), peer: peerText().replacing(#""dns_label":"nas.example.net","#, with: ""))
        model.name = "cellar"
        #expect(text(try #require(model.warning()).consequence) == "The DNS name changes with the name. Whatever uses the old one no longer finds this peer.")
    }

    /// Somebody else renamed it while the form was open, so the DNS name from then is not the current one.
    @Test func aDNSNameThatIsOutOfDateIsNotNamed() async throws {
        let scene = try await PeerScene()
        scene.show(peerText(name: "attic"))
        let model = try form(scene)
        model.name = "cellar"
        await model.save()
        model.choices["name"] = .mine
        model.resolve()
        let says = text(try #require(model.warning()).consequence)
        #expect(!says.contains("nas.example.net"))
        #expect(says.contains("the old one"))
    }

    /// The server counts from the last login, also while the peer is connected.
    @Test func aLoginThatExpiresCanCutOffThePeer() async throws {
        let scene = try await PeerScene()
        for (own, isWarned) in [([], false), (["100.64.0.1"], true)] as [(Set<String>, Bool)] {
            let model = try form(scene, peer: lasting, ownAddresses: own)
            model.isLoginExpirationEnabled = true
            let warning = try #require(model.warning())
            let says = text(warning.consequence)
            #expect(says.contains("may go offline soon") && says.contains("until someone signs in on it"))
            #expect((warning.selfLockout != nil) == isWarned)
        }
    }

    /// The server counts only while the peer is offline.
    @Test func aLoginThatExpiresWhenInactiveCutsOffNobodyWhoIsConnected() async throws {
        let model = try form(await PeerScene(), ownAddresses: ["100.64.0.1"])
        model.isInactivityExpirationEnabled = true
        let warning = try #require(model.warning())
        #expect(text(warning.consequence) == "After it was offline for too long, this peer may need a new sign-in before it can connect.")
        #expect(warning.selfLockout == nil)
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

    /// One short paragraph each, in the order of the form.
    @Test func allRisksTogetherAreOneQuestion() async throws {
        let model = try form(await PeerScene(), peer: lasting, ownAddresses: ["100.64.0.1"])
        model.name = "cellar"
        model.ip = "100.64.0.9"
        model.ipv6 = "fd00::9"
        model.isSSHEnabled = false
        model.isLoginExpirationEnabled = true
        model.isInactivityExpirationEnabled = true
        model.setMembership(in: try #require(model.groups.first { $0.name == "servers" }), false)
        let warning = try #require(model.warning())
        let parts = text(warning.consequence).components(separatedBy: "\n\n")
        let marks = ["nas.example.net", "to 100.64.0.9", "to fd00::9", "SSH", "go offline soon", "offline for too long", "leaves 1 group: servers", "1 policy"]
        #expect(parts.count == marks.count)
        for (part, mark) in zip(parts, marks) { #expect(part.contains(mark)) }
        #expect(warning.selfLockout != nil)
    }

    /// Names come from the server and must not count as a format.
    @Test func aNameWithPercentSignsStaysAsItIs() async throws {
        let model = try form(await PeerScene(), peer: peerText(name: "100%@ %d **x**"))
        model.isSSHEnabled = false
        #expect(text(try #require(model.warning()).title) == "Save the changes to the peer “100%@ %d **x**”?")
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

    /// A lock takes the page away, and the change goes on without it.
    @Test func aConfirmedChangeFinishesWithoutThePage() async throws {
        let scene = try await PeerScene()
        scene.server.answer("PUT /api/peers/p1", 200, peerText(ssh: false))
        scene.server.answer("GET /api/groups/g-servers", 200, groupText("servers", ["p1"]))
        scene.server.answer("PUT /api/groups/g-servers", 200, groupText("servers", []))
        let gate = Gate()
        gate.close()
        scene.server.hold("GET /api/peers/p1", at: gate)
        weak var page: PeerDetailModel?
        func start() async throws -> Task<Void, Never> {
            let (open, _) = try await scene.page()
            page = open
            await open.edit()
            let form = try #require(open.editing)
            form.isSSHEnabled = false
            form.setMembership(in: try #require(form.groups.first { $0.name == "servers" }), false)
            return Task { await form.save() }
        }
        let save = try await start()
        await gate.waitForArrival()
        scene.model.lock()
        #expect(page == nil)
        gate.open()
        await save.value
        #expect(scene.writes == ["PUT /api/peers/p1", "PUT /api/groups/g-servers"])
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

    /// Even if the list cannot be loaded. `RecordStoreTests` has the older answer that still has the peer.
    @Test func aDeletedPeerLeavesTheList() async throws {
        let scene = try await PeerScene()
        scene.server.answer("DELETE /api/peers/p1")
        scene.server.answer("GET /api/peers", 500, onceSent: "DELETE /api/peers/p1")
        let (warning, page, store) = try await question(scene)
        #expect(!page.isDeleted)
        await warning.perform()
        #expect(page.isDeleted)
        #expect(page.peer == nil)
        #expect(scene.server.lines.count { $0 == "GET /api/peers" } == 2)
        #expect(store.list?.items.isEmpty == true)
        #expect(store.problem != nil)
    }

    /// The page and its stores stay when the mode changes, and only the view gets the changed session.
    @Test func anOpenPageFollowsReadOnlyMode() async throws {
        let scene = try await PeerScene()
        try scene.model.setReadOnly(true, for: scene.home)
        let (page, _) = try await scene.page()
        try scene.model.setReadOnly(false, for: scene.home)
        await page.edit()
        let form = try #require(page.editing)
        scene.server.answer("PUT /api/peers/p1", 200, peerText(name: "attic"))
        form.name = "attic"
        await form.save()
        #expect(scene.writes == ["PUT /api/peers/p1"])
        page.finishEditing()
        let warning = try #require(await page.deleteWarning())
        try scene.model.setReadOnly(true, for: scene.home)
        await warning.perform()
        #expect(page.deleteProblem == .readOnly)
        #expect(scene.writes.count == 1)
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

    /// The change without an answer is on the server. A form with the old values would call it somebody else's.
    @Test func theFormAfterAnOldValueStartsWithTheCurrentOne() async throws {
        let scene = try await PeerScene()
        let (page, _) = try await pageWithANotice(scene)
        scene.show(peerText(name: "cellar"))
        await page.edit()
        let form = try #require(page.editing)
        #expect(form.name == "cellar")
        #expect(page.report == nil)
        scene.server.answer("PUT /api/peers/p1", 200, peerText(name: "attic"))
        form.name = "attic"
        await form.save()
        #expect(form.conflicts.isEmpty)
        #expect(form.report != nil)
    }

    /// Without the current values there is no form, and the notice says why once more.
    @Test func theFormWaitsForTheCurrentValues() async throws {
        let scene = try await PeerScene()
        let (page, _) = try await pageWithANotice(scene)
        let notices = page.noticeCount
        await page.edit()
        #expect(page.editing == nil)
        #expect(!page.isPreparing)
        #expect(page.report != nil)
        #expect(page.noticeCount == notices + 1)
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

    /// The user closes the form, but the change may be on the server.
    @Test(arguments: [true, false]) func aClosedFormLeavesWhatItKnows(_ isKnown: Bool) async throws {
        let scene = try await PeerScene()
        let (page, _) = try await scene.page()
        await page.edit()
        let form = try #require(page.editing)
        scene.server.answer("PUT /api/peers/p1", 422, #"{"message":"no"}"#)
        if isKnown { scene.show(peerText(ip: "100.64.0.9")) } else { scene.server.answer("GET /api/peers", 500) }
        // The look before the change has to show the old address.
        scene.server.answer("GET /api/peers/p1", 200, peerText())
        form.ip = "100.64.0.9"
        form.name = "cellar"
        await form.save()
        page.editing = nil
        let report = try #require(page.report)
        #expect(!report.isEmpty)
        #expect(text(report.title) == (isKnown ? "Only this was saved: 100.64.0.9" : "The change may not have been saved completely."))
        #expect(report.sentences.map(text).contains { $0.contains("old values") } == !isKnown)
        scene.show(peerText())
        await page.refresh()
        #expect(page.report == nil)
    }

    @Test func aFormClosedWithoutSavingLeavesNothing() async throws {
        let (page, _) = try await PeerScene().page()
        await page.edit()
        page.editing?.name = "cellar"
        page.editing = nil
        #expect(page.report == nil)
        #expect(page.noticeCount == 0)
    }

    /// A lock takes the view away with the form open. The data of the session must not stay in memory.
    @Test func thePageAndItsFormAreReleased() async throws {
        let scene = try await PeerScene()
        weak var page: PeerDetailModel?
        weak var form: PeerEditModel?
        weak var store: PeerStore?
        func open() async throws {
            let (opened, peers) = try await scene.page()
            await opened.edit()
            (page, form, store) = (opened, opened.editing, peers)
            #expect(form != nil)
        }
        try await open()
        scene.model.lock()
        #expect(page == nil)
        #expect(form == nil)
        #expect(store == nil)
    }

    /// The second refusal is the same, but it is a new one.
    @Test func theSameRefusalTwiceIsTwoNotices() async throws {
        let scene = try await PeerScene()
        scene.server.answer("DELETE /api/peers/p1", 403)
        let (page, _) = try await scene.page()
        await (try #require(await page.deleteWarning())).perform()
        #expect(page.noticeCount == 1)
        let second = try #require(await page.deleteWarning())
        // Gone while the user is asked again, so its return can be seen.
        #expect(page.deleteProblem == nil)
        await second.perform()
        #expect(page.deleteProblem == .forbidden)
        #expect(page.noticeCount == 2)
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
