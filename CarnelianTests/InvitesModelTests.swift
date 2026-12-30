import Foundation
import NetBirdKit
import Security
import Testing
@testable import Carnelian

@Suite(.timeLimit(.minutes(1)))
struct InvitesModelTests {
    private let renew = "POST /api/users/invites/i-kim/regenerate", delete = "DELETE /api/users/invites/i-kim"

    private func scene(_ invites: String...) async throws -> (UserScene, InvitesModel) {
        let scene = try await UserScene()
        scene.server.answer("GET /api/users/invites", 200, "[\((invites.isEmpty ? [inviteText()] : invites).joined(separator: ","))]")
        let model = InvitesModel(invites: InviteStore(session: scene.session), groups: scene.groups, isLocalLoginDisabled: false, session: scene.session)
        await model.refresh()
        return (scene, model)
    }

    private func question(_ action: InvitesModel.Action, _ model: InvitesModel) throws -> ChangeWarning {
        let invite = try #require(model.visible?.first)
        return try #require(model.warning(for: action, invite))
    }

    @Test func renewingAsks() async throws {
        let (scene, model) = try await scene()
        scene.server.answer(renew, 200, #"{"invite_token":"nbi_new","invite_expires_at":"2099-01-02T03:04:05Z"}"#)
        model.dashboard.text = "dash.example.com"
        let question = try question(.renew, model)
        #expect(text(question.title) == "Renew the invite for Kim?")
        #expect(text(question.consequence).contains("The old one stops working at once"))
        #expect(text(question.consequence).contains("works for 3 days and leads to https://dash.example.com."))
        #expect(scene.writes.isEmpty)
        await question.perform()
        #expect(scene.writes == [renew])
        #expect(try scene.body(renew)["expires_in"] == .int(3 * 86_400))
        #expect(model.secret?.text == "https://dash.example.com/invite?token=nbi_new")
        #expect(model.failure == nil)
        model.forgetSecret()
        #expect(model.secret == nil)
    }

    @Test func deletingAsks() async throws {
        let (scene, model) = try await scene()
        scene.server.answer(delete)
        scene.server.answer("GET /api/users/invites", 200, "[]", onceSent: delete)
        let question = try question(.delete, model)
        #expect(scene.writes.isEmpty)
        await question.perform()
        #expect(scene.writes == [delete])
        #expect(model.visible?.isEmpty == true)
        #expect(model.failure == nil)
    }

    @Test func aLostRenewalMayHaveKilledTheOldLink() async throws {
        let (scene, model) = try await scene()
        scene.server.fail(renew, URLError(.networkConnectionLost))
        await (try question(.renew, model)).perform()
        #expect(scene.writes == [renew])
        #expect(model.secret == nil)
        let failure = try #require(model.failure)
        #expect(text(failure.title) == "The invite may have been renewed")
        #expect(text(failure.sentences[0]).contains("The old link may not work any more."))
        #expect(model.noticeCount == 1)
    }

    @Test(arguments: [true, false]) func aLostDeletionLooksAtTheList(_ isGone: Bool) async throws {
        let (scene, model) = try await scene()
        scene.server.fail(delete, URLError(.networkConnectionLost))
        if isGone { scene.server.answer("GET /api/users/invites", 200, "[]", onceSent: delete) }
        await (try question(.delete, model)).perform()
        let failure = try #require(model.failure)
        #expect(text(failure.title) == (isGone ? "The invite is gone" : "The invite may not have been deleted"))
        #expect(scene.writes == [delete])
    }

    /// It may be the entry that could not be read.
    @Test func aListWithABrokenEntryDoesNotSayThatTheInviteIsGone() async throws {
        let (scene, model) = try await scene()
        scene.server.fail(delete, URLError(.networkConnectionLost))
        scene.server.answer("GET /api/users/invites", 200, "[5]", onceSent: delete)
        await (try question(.delete, model)).perform()
        let failure = try #require(model.failure)
        #expect(failure.isListed == nil)
        #expect(text(failure.title) == "The invite may not have been deleted")
        #expect(failure.sentences.map(text) == ["Carnelian could not check the whole list, so the invite may still be there."])
    }

    @Test(arguments: [true, false]) func aLockDropsTheNewLink(_ answers: Bool) async throws {
        let (scene, model) = try await scene()
        // Without a token the answer says nothing.
        scene.server.answer(renew, 200, answers ? #"{"invite_token":"nbi_new"}"# : "{}")
        let gate = Gate()
        gate.close()
        scene.server.hold(renew, at: gate)
        let question = try question(.renew, model)
        let running = Task { await question.perform() }
        await gate.waitForArrival()
        scene.peers.model.lock()
        gate.open()
        await running.value
        #expect(model.secret?.text == nil)
        #expect(scene.peers.app.changes.note == ConfirmedChanges.Note(change: .inviteRenewal, isDone: answers))
    }

    @Test func aGroupThatIsGoneIsCounted() async throws {
        let (scene, model) = try await scene(inviteText(groups: ["g-lab", "g-gone"]))
        let invite = try #require(model.visible?.first)
        #expect(model.missingGroupCount(of: invite) == 1)
        #expect(model.groupNames(of: invite) == ["lab"])
        // An old list proves nothing.
        scene.server.answer("GET /api/groups", 500)
        await model.refresh()
        #expect(model.missingGroupCount(of: invite) == nil)
        #expect(model.hasUnknownGroups(invite))
        // Those the app knows are all there is to say.
        let known = try #require(try UserInvite(raw: json(inviteText(groups: ["g-lab"]))))
        #expect(!model.hasUnknownGroups(known))
        scene.server.answer("GET /api/groups", 200, "[\(groupText("lab", []))]")
        await model.refresh()
        #expect(!model.hasUnknownGroups(invite))
        // An entry that cannot be read could be the group.
        scene.server.answer("GET /api/groups", 200, "[5,\(groupText("lab", []))]")
        await model.refresh()
        #expect(model.missingGroupCount(of: invite) == nil)
        #expect(model.hasUnknownGroups(invite))
    }

    @Test func withoutTheRightToReadGroupsTheInviteSaysSo() async throws {
        let (scene, _) = try await scene(inviteText(groups: ["g-lab"]))
        // Never read at all.
        let model = InvitesModel(invites: InviteStore(session: scene.session), groups: GroupStore(session: scene.session), isLocalLoginDisabled: false, session: scene.session)
        scene.server.answer("GET /api/groups", 500)
        await model.refresh()
        let invite = try #require(model.visible?.first)
        #expect(model.hasUnknownGroups(invite))
    }

    @Test func aDeletionIsNotAboutTheDashboard() async throws {
        let (scene, model) = try await scene()
        scene.peers.app.keychain.fail { call, _ in call == .add || call == .update ? errSecInteractionNotAllowed : nil }
        model.dashboard.text = "dash.example.com"
        await (try question(.renew, model)).perform()
        #expect(model.dashboard.isNotStored)
        #expect(scene.writes.isEmpty)
        scene.server.fail(delete, URLError(.networkConnectionLost))
        await (try question(.delete, model)).perform()
        #expect(scene.writes == [delete])
        #expect(!model.dashboard.isNotStored)
        #expect(model.failure != nil)
    }

    @Test func nobodyRenewsALinkThatNobodyCanUse() async throws {
        let (scene, _) = try await scene()
        let model = InvitesModel(invites: InviteStore(session: scene.session), groups: scene.groups, isLocalLoginDisabled: true, session: scene.session)
        #expect(!model.offers(.renew, scene.session))
        #expect(model.offers(.delete, scene.session))
    }

    /// Whoever sees the button gets the advice, and nobody else.
    @Test(arguments: [(true, false), (false, true)]) func theAdviceFollowsTheButtons(_ update: Bool, _ delete: Bool) async throws {
        let (_, model) = try await scene()
        let session = try await session(update: update, delete: delete)
        let link = ShownSecret.Kind.inviteLink(email: "kim@new.example", expiresAt: nil), password = ShownSecret.Kind.password(email: "kim@new.example")
        #expect(model.offers(.renew, session) == update)
        #expect(text(link.wayBack(in: session)).contains("somebody who may change users") == !update)
        #expect(model.offers(.delete, session) == delete)
        #expect(text(password.wayBack(in: session)).contains("somebody who may delete users") == !delete)
    }

    /// "Done" brings the list back, and a question that still runs would come back with it.
    @Test func theQuestionEndsWithTheNewLink() async throws {
        let (scene, model) = try await scene()
        scene.server.answer(renew, 200, #"{"invite_token":"nbi_new"}"#)
        let question = try question(.renew, model)
        let gate = Gate()
        gate.close()
        scene.server.hold("GET /api/users/invites", at: gate)
        let running = question.run.start(question.perform) {}
        await wait { model.secret != nil }
        await gate.waitForArrival()
        await wait(atMost: .seconds(1)) { question.run.isFinished }
        #expect(question.run.isFinished)
        gate.open()
        await running?.value
    }

    @Test func anInviteExpiresWhileTheListIsOpen() async throws {
        let (_, model) = try await scene(inviteText(expires: "2027-01-01T00:00:00Z"))
        let invite = try #require(model.visible?.first)
        #expect(InvitesModel.isExpired(invite, now: try Date("2026-12-31T00:00:00Z", strategy: .iso8601)) == false)
        #expect(InvitesModel.isExpired(invite, now: try Date("2027-01-01T00:00:00Z", strategy: .iso8601)) == true)
    }

    @Test func withoutADashboardNothingIsRenewed() async throws {
        let (_, model) = try await scene()
        model.dashboard.text = "http://dash.example.com"
        let invite = try #require(model.visible?.first)
        #expect(model.warning(for: .renew, invite) == nil)
        #expect(model.warning(for: .delete, invite) != nil)
    }

    @Test func rightsComeFromTheCurrentSession() async throws {
        let (scene, model) = try await scene()
        #expect(model.offers(.renew, scene.session))
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        let now = try scene.peers.session
        #expect(!model.offers(.renew, now))
        #expect(!model.offers(.delete, now))
    }
}
