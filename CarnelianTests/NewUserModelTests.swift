import Foundation
import NetBirdKit
import SwiftUI
import Testing
@testable import Carnelian

nonisolated func inviteText(_ id: String = "i-kim", email: String = "kim@new.example", token: String? = nil, expires: String = "2099-01-02T03:04:05Z", groups: [String] = [], isExpired: Bool = false) -> String {
    let groups = groups.map { "\"\($0)\"" }.joined(separator: ",")
    return #"{"id":"\#(id)","name":"Kim","email":"\#(email)","role":"user","auto_groups":[\#(groups)],"expires_at":"\#(expires)","created_at":"2026-12-29T00:00:00Z","expired":\#(isExpired)\#(token.map { #","invite_token":"\#($0)""# } ?? "")}"#
}

/// What a server answers for a new user, with the password only in this one answer.
nonisolated private func newUserText(password: String?) -> String {
    userText("u-new", name: "Kim", status: "invited").replacing(#""email":"u-new@example.com""#, with: #""email":"kim@new.example""# + (password.map { #","password":"\#($0)""# } ?? ""))
}

@Suite(.timeLimit(.minutes(1)))
struct NewUserModelTests {
    private let createInvite = "POST /api/users/invites", createUser = "POST /api/users"

    private func scene(builtInLogin: Bool = true, disabled: Bool = false, readsAccount: Bool = true) async throws -> UserScene {
        let scene = try await UserScene(readsAccount: readsAccount)
        scene.server.answer("GET /api/accounts", 200, #"[{"id":"a","settings":{"embedded_idp_enabled":\#(builtInLogin),"local_auth_disabled":\#(disabled)}}]"#)
        scene.server.answer("GET /api/users/invites", 200, "[]")
        return scene
    }

    private func form(_ scene: UserScene, isServiceUser: Bool = false, filled: Bool = true) async throws -> (NewUserModel, UserSheets) {
        let sheets = UserSheets(users: scene.users, groups: scene.groups, session: scene.session)
        await sheets.startNew(isServiceUser: isServiceUser, scene.session)
        guard case .new(let form)? = sheets.sheet else { throw APIError.unexpectedResponse }
        if filled {
            form.name = " Kim "
            if !isServiceUser { form.email = " kim@new.example " }
        }
        return (form, sheets)
    }

    private func secret(_ form: NewUserModel) -> ShownSecret? { if case .secret(let secret, _)? = form.ending { secret } else { nil } }

    // MARK: Ways

    @Test func anInviteIsTheSuggestion() async throws {
        let scene = try await scene()
        scene.server.answer(createInvite, 200, inviteText(token: "nbi_made+up"))
        let (form, _) = try await form(scene)
        #expect(form.ways == [.link, .password])
        #expect(form.way == .link)
        #expect(form.days == 3)
        form.autoGroupIDs = ["g-lab"]
        await form.save()
        let body = try scene.body(createInvite)
        #expect(body["name"] == .string("Kim"))
        #expect(body["email"] == .string("kim@new.example"))
        #expect(body["role"] == .string("user"))
        #expect(body["expires_in"] == .int(3 * 86_400))
        #expect(body["auto_groups"] == .array([.string("g-lab")]))
        #expect(secret(form)?.text == "https://home.example.com/invite?token=nbi_made%2Bup")
        #expect(secret(form)?.kind == .inviteLink(email: "kim@new.example", expiresAt: try Date("2099-01-02T03:04:05Z", strategy: .iso8601)))
        #expect(scene.writes == [createInvite])
        #expect(scene.peers.app.changes.note == nil)
        // Neither the keychain nor the settings have seen it.
        #expect(!"\(scene.peers.app.keychain.items) \(scene.peers.app.defaults.dictionaryRepresentation())".contains("nbi_made"))
    }

    @Test func theServerMakesUpThePassword() async throws {
        let scene = try await scene()
        scene.server.answer(createUser, 200, newUserText(password: "made-up-pass"))
        let (form, _) = try await form(scene)
        form.way = .password
        await form.save()
        #expect(secret(form)?.text == "made-up-pass")
        #expect(secret(form)?.kind == .password(email: "kim@new.example"))
        #expect(try scene.body(createUser)["password"] == nil)
        #expect(scene.writes == [createUser])
    }

    @Test func withoutBuiltInLoginThereIsNoLink() async throws {
        let scene = try await scene(builtInLogin: false)
        scene.server.answer(createUser, 200, newUserText(password: nil))
        let (form, sheets) = try await form(scene)
        #expect(form.ways == [.invitation])
        #expect(!sheets.offersInvites(scene.session))
        await form.save()
        guard case .created(let user)? = form.ending else { Issue.record("not created"); return }
        #expect(user.id == "u-new")
        #expect(scene.writes == [createUser])
    }

    @Test func aServerThatCannotInviteSaysSo() async throws {
        let scene = try await scene(builtInLogin: false)
        scene.server.answer(createUser, 412, #"{"message":"IdP manager must be enabled to send user invites","code":412}"#)
        let (form, _) = try await form(scene)
        await form.save()
        #expect(form.ending == nil)
        #expect(text(form.noticeTitle) == "The user was not created")
        #expect(form.quote?.contains("IdP manager must be enabled") == true)
    }

    @Test func switchedOffLocalLoginsOfferNobody() async throws {
        let (form, _) = try await form(try await scene(disabled: true))
        #expect(form.isSwitchedOff)
        #expect(form.ways.isEmpty)
        #expect(!form.canSave)
        // Service users need no login.
        let (service, _) = try await self.form(try await scene(disabled: true), isServiceUser: true)
        #expect(service.canSave)
    }

    @Test func anUnreadableAccountLeavesItToTheServer() async throws {
        let scene = try await scene(readsAccount: false)
        scene.server.answer(createUser, 200, newUserText(password: nil))
        let (form, sheets) = try await form(scene)
        #expect(form.ways == [.link, .password])
        #expect(sheets.offersInvites(scene.session))
        form.way = .password
        await form.save()
        // Another login service shows no password, so nothing is lost.
        guard case .created? = form.ending else { Issue.record("not created"); return }
    }

    // MARK: What can be entered

    @Test(arguments: [true, false]) func ownerIsNeverOfferedForNewUsers(_ isServiceUser: Bool) async throws {
        let (form, _) = try await form(try await scene(), isServiceUser: isServiceUser)
        #expect(form.roles == ["admin", "network_admin", "auditor", "user"])
        #expect(form.role == "user")
        form.role = "owner"
        #expect(!form.canSave)
    }

    @Test func allIsNeverOffered() async throws {
        let (form, _) = try await form(try await scene())
        #expect(form.groups?.map(\.id) == ["g-lab", "g-servers"])
    }

    @Test(arguments: ["", " ", "kim", "@example.com", "kim@", "kim@a@b", "kim lee@example.com"]) func aWrongEmailSendsNothing(_ email: String) async throws {
        let scene = try await scene()
        let (form, _) = try await form(scene)
        #expect(form.canSave)
        form.email = email
        #expect(!form.canSave)
        await form.save()
        #expect(scene.writes.isEmpty)
    }

    @Test func nameDaysAndDashboardCount() async throws {
        let (form, _) = try await form(try await scene())
        form.name = "  "
        #expect(!form.canSave)
        form.name = "Kim"
        for days in [0, 31] {
            form.days = days
            #expect(!form.canSave)
        }
        form.days = 30
        #expect(form.canSave)
        form.dashboard.text = "http://dash.example.com"
        #expect(!form.canSave)
        // Nobody needs it for a password.
        form.way = .password
        #expect(form.canSave)
    }

    @Test func aTakenEmailComesFromTheServer() async throws {
        let scene = try await scene()
        scene.server.answer(createInvite, 409, #"{"message":"invite already exists for this email","code":409}"#)
        let (form, _) = try await form(scene)
        await form.save()
        #expect(text(form.noticeTitle) == "The invite was not created")
        #expect(form.quote?.contains("invite already exists for this email") == true)
        #expect(form.canSave)
    }

    @Test func aGroupThatIsGoneIsNotSent() async throws {
        let scene = try await scene()
        let (form, _) = try await form(scene)
        form.autoGroupIDs = ["g-lab"]
        scene.server.answer("GET /api/groups", 200, "[\(groupText("All", [])),\(groupText("servers", []))]")
        await form.save()
        #expect(scene.writes.isEmpty)
        #expect(form.groups?.map(\.id) == ["g-servers"])
        #expect(form.autoGroupIDs.isEmpty)
        #expect(form.noticeSentences.map(text).first?.hasPrefix("Carnelian could not check the chosen groups") == true)
    }

    // MARK: Lost answers

    @Test(arguments: [true, false]) func aLostAnswerSaysTheSecretIsGone(_ isInvite: Bool) async throws {
        let scene = try await scene()
        let (form, _) = try await form(scene)
        if isInvite {
            scene.server.fail(createInvite, URLError(.networkConnectionLost))
            scene.server.answer("GET /api/users/invites", 200, "[\(inviteText(email: "KIM@new.example"))]", onceSent: createInvite)
        } else {
            form.way = .password
            scene.server.fail(createUser, URLError(.networkConnectionLost))
            scene.show(meText, userText(), newUserText(password: nil), onceSent: createUser)
        }
        await form.save()
        switch form.ending {
        case .inviteWithoutLink(let email)?: #expect(isInvite && email == "kim@new.example")
        case .found(let user, mayHavePassword: true)?: #expect(!isInvite && user.id == "u-new")
        default: Issue.record("The form does not say that the secret is lost")
        }
        await form.save()
        #expect(scene.writes.count == 1)
    }

    /// An answer that the app can read, but without what it is about.
    @Test(arguments: [true, false]) func anAnswerWithoutTheSecretSaysSo(_ isInvite: Bool) async throws {
        let scene = try await scene()
        let (form, _) = try await form(scene)
        if isInvite {
            scene.server.answer(createInvite, 200, inviteText())
            scene.server.answer("GET /api/users/invites", 200, "[\(inviteText())]", onceSent: createInvite)
        } else {
            form.way = .password
            scene.server.answer(createUser, 200, newUserText(password: nil))
        }
        await form.save()
        switch form.ending {
        case .inviteWithoutLink?: #expect(isInvite)
        case .userWithoutPassword?: #expect(!isInvite)
        default: Issue.record("The form does not say that the secret is lost")
        }
    }

    @Test func aLostAnswerWithoutAnInviteCanBeTriedAgain() async throws {
        let scene = try await scene()
        let (form, _) = try await form(scene)
        scene.server.fail(createInvite, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.saved == .notThere)
        #expect(form.ending == nil)
        #expect(text(form.noticeTitle) == "The invite is not on the server")
        // It came through after all, only late. The second try looks before it sends.
        scene.server.answer("GET /api/users/invites", 200, "[\(inviteText())]")
        await form.save()
        guard case .inviteWithoutLink? = form.ending else { Issue.record("sent twice"); return }
        #expect(scene.writes.count == 1)
    }

    enum Made: CaseIterable { case serviceUser, invite, password }

    /// The clear no is only about the second one, also if that is about somebody else.
    @Test(arguments: Made.allCases, [true, false]) func aRefusalDoesNotSettleTheAttemptBefore(_ made: Made, _ isSomebodyElse: Bool) async throws {
        let scene = try await scene(), isInvite = made == .invite, line = isInvite ? createInvite : createUser
        let (form, sheets) = try await form(scene, isServiceUser: made == .serviceUser)
        if made == .password { form.way = .password }
        scene.server.fail(line, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.saved == .notThere)
        scene.server.stopFailing(line)
        scene.server.answer(line, 422, #"{"message":"no"}"#)
        if isSomebodyElse { (form.name, form.email) = ("Lee", made == .serviceUser ? "" : "lee@new.example") }
        await form.save()
        #expect(scene.writes == [line, line] && form.saved == .notThere && form.canSave)
        #expect(text(form.noticeTitle) == (isInvite ? "The invite is not on the server" : "The user is not on the server"))
        #expect(form.noticeSentences.map(text) == [
            "The server did not confirm it, and it is not in the list. You can try again.", "The latest attempt did not work.",
            text(APIError.rejected(message: "no").reasonForInvites.text),
        ])
        #expect(form.quote == "“no”")
        // The first one was only slow.
        switch made {
        case .serviceUser: scene.show(meText, userText("u-new", name: "Kim", isService: true))
        case .invite: scene.server.answer("GET /api/users/invites", 200, "[\(inviteText())]")
        case .password: scene.show(meText, newUserText(password: nil))
        }
        await form.save()
        #expect(scene.writes == [line, line])
        switch form.ending {
        case .inviteWithoutLink(let email)?: #expect(isInvite && email == "kim@new.example")
        case .found(let user, let mayHavePassword)?: #expect(!isInvite && user.id == "u-new" && mayHavePassword == (made == .password))
        default: Issue.record("The form does not say that the first one arrived")
        }
        sheets.sheet = nil
        #expect(sheets.report == nil)
    }

    @Test(arguments: Made.allCases) func closingAfterARefusalLeavesTheNotice(_ made: Made) async throws {
        let scene = try await scene(), isInvite = made == .invite, line = isInvite ? createInvite : createUser
        let (form, sheets) = try await form(scene, isServiceUser: made == .serviceUser)
        if made == .password { form.way = .password }
        scene.server.fail(line, URLError(.networkConnectionLost))
        await form.save()
        scene.server.stopFailing(line)
        scene.server.answer(line, 422, #"{"message":"no"}"#)
        await form.save()
        sheets.sheet = nil
        #expect(sheets.report.map(text) == (isInvite ? "The invite may have been created" : "The user may have been created"))
        #expect(sheets.noticeCount == 1)
        // The form had looked, and it was not there.
        #expect(!text(sheets.reportText).contains("could not find out"))
    }

    @Test func closingWithoutAListSaysThatNobodyKnows() async throws {
        let scene = try await scene()
        let (form, sheets) = try await form(scene)
        scene.server.fail(createInvite, URLError(.networkConnectionLost))
        await form.save()
        scene.server.answer("GET /api/users/invites", 500)
        await form.save()
        sheets.sheet = nil
        #expect(form.saved == .unknown && text(sheets.reportText).contains("could not find out"))
    }

    /// The two are in different lists, and the notice is about the one that is open.
    @Test func aRefusedPasswordDoesNotSettleTheInviteBefore() async throws {
        let scene = try await scene()
        let (form, sheets) = try await form(scene)
        scene.server.fail(createInvite, URLError(.networkConnectionLost))
        await form.save()
        form.way = .password
        scene.server.answer(createUser, 409, #"{"message":"taken"}"#)
        await form.save()
        #expect(scene.writes == [createInvite, createUser])
        #expect(text(form.noticeTitle) == "The invite is not on the server" && form.quote?.contains("taken") == true)
        // Without its list nothing more is sent.
        scene.server.answer("GET /api/users/invites", 500)
        await form.save()
        #expect(form.saved == .unknown && scene.writes.count == 2)
        #expect(text(form.noticeTitle) == "The invite may have been created")
        scene.server.answer("GET /api/users/invites", 200, "[\(inviteText())]")
        await form.save()
        guard case .inviteWithoutLink(email: "kim@new.example")? = form.ending else { Issue.record("not found"); return }
        #expect(scene.writes.count == 2)
        sheets.sheet = nil
    }

    /// The second one is lost too, and then the first one turns up.
    @Test func aSecondLossDoesNotHideTheFirst() async throws {
        let scene = try await scene()
        let (form, _) = try await form(scene)
        form.way = .password
        scene.server.fail(createUser, URLError(.networkConnectionLost))
        await form.save()
        (form.name, form.email) = ("Lee", "lee@new.example")
        await form.save()
        #expect(form.saved == .notThere && scene.writes == [createUser, createUser])
        scene.show(meText, newUserText(password: nil))
        await form.save()
        guard case .found(let user, mayHavePassword: true)? = form.ending else { Issue.record("not found"); return }
        #expect(user.id == "u-new" && scene.writes.count == 2)
    }

    @Test func withoutAListNothingIsSentAgain() async throws {
        let scene = try await scene()
        let (form, sheets) = try await form(scene)
        scene.server.fail(createInvite, URLError(.networkConnectionLost))
        scene.server.fail("GET /api/users/invites", URLError(.notConnectedToInternet), after: createInvite)
        await form.save()
        #expect(form.saved == .unknown)
        #expect(text(form.noticeTitle) == "The invite may have been created")
        await form.save()
        #expect(scene.writes.count == 1)
        // Whoever gives up still hears about it.
        sheets.sheet = nil
        #expect(sheets.report.map(text) == "The invite may have been created")
        #expect(sheets.noticeCount == 1)
        // Neither the users nor an invite list that is not whole say anything about it.
        await scene.users.load()
        #expect(sheets.report != nil)
        await sheets.invites.load()
        #expect(sheets.report != nil)
        scene.server.answer("GET /api/users/invites", 200, "[5]")
        // No longer fails, because nobody sends that.
        scene.server.fail("GET /api/users/invites", URLError(.notConnectedToInternet), after: "never")
        await sheets.invites.load()
        #expect(sheets.invites.list?.skipped == 1)
        #expect(sheets.report != nil)
        scene.server.answer("GET /api/users/invites", 200, "[]")
        await sheets.invites.load()
        #expect(sheets.report == nil)
    }

    @Test func anUnknownUserIsSettledByTheUsers() async throws {
        let scene = try await scene()
        let (form, sheets) = try await form(scene)
        form.way = .password
        scene.server.fail(createUser, URLError(.networkConnectionLost))
        scene.server.answer("GET /api/users", 200, "[5]")
        await form.save()
        #expect(form.saved == .unknown)
        sheets.sheet = nil
        #expect(sheets.report.map(text) == "The user may have been created")
        await sheets.invites.load()
        await scene.users.load()
        #expect(sheets.report != nil)
        scene.show(meText)
        await scene.users.load()
        #expect(sheets.report == nil)
    }

    /// The answer that got lost was most likely "taken".
    @Test func somebodyWithTheAddressFromBeforeIsNamed() async throws {
        let scene = try await scene()
        scene.show(meText, userText("u-old", name: "Kim").replacing("u-old@example.com", with: "KIM@new.example"))
        let (form, _) = try await form(scene)
        form.way = .password
        scene.server.fail(createUser, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.ending == nil)
        #expect(text(form.noticeTitle) == "Somebody has this email address already")
        #expect(form.noticeSentences.map(text) == ["The server did not confirm a new user. Somebody with this address was in the list before you tried."])
        // Another address is a new attempt.
        form.email = "lee@new.example"
        scene.server.fail(createUser, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.saved == .notThere)
        #expect(scene.writes == [createUser, createUser])
    }

    @Test func aLostPasswordIsAboutWhatWasSent() async throws {
        let scene = try await scene(readsAccount: false)
        let (form, _) = try await form(scene)
        form.way = .password
        scene.server.fail(createUser, URLError(.networkConnectionLost))
        await form.save()
        form.way = .link
        scene.show(meText, newUserText(password: nil))
        await form.save()
        #expect(scene.writes == [createUser])
        // Somebody else may have made them, so nobody is told to delete them.
        #expect(text(try #require(form.outcome(in: scene.session)).text) == """
            The server did not confirm the new user. Kim is in the list now and may be the one, if nobody else created them meanwhile.

            If the server made up a password, Carnelian did not get it and cannot fetch it later. Ask whoever else manages this network before you do anything with this user.
            """)
    }

    @Test(arguments: [
        (true, true, "If nobody else made it, renew it to get a new link, or delete it."), (true, false, "If nobody else made it, renew it to get a new link."),
        (false, true, "If nobody else made it, somebody who may change users has to renew it to get a new link."),
        (false, false, "If nobody else made it, somebody who may change users has to renew it to get a new link."),
    ]) func theAdviceForALostLinkFollowsTheRights(_ update: Bool, _ delete: Bool, _ advice: String) async throws {
        let scene = try await scene()
        scene.server.answer(createInvite, 200, inviteText())
        scene.server.answer("GET /api/users/invites", 200, "[\(inviteText())]", onceSent: createInvite)
        let (form, _) = try await form(scene)
        await form.save()
        let words = try #require(form.outcome(in: try await session(update: update, delete: delete)))
        #expect(text(words.text) == "The server did not confirm the invite. One for kim@new.example is in the list now and may be the one, if nobody else made it meanwhile. Carnelian did not get its link and cannot fetch it later.\n\n" + advice)
    }

    @Test func whoMayNotDeleteIsNotToldTo() async throws {
        let scene = try await scene()
        scene.server.answer(createUser, 200, newUserText(password: nil))
        let (form, _) = try await form(scene)
        form.way = .password
        await form.save()
        let mayNot = try await session(update: true, delete: false)
        #expect(text(try #require(form.outcome(in: scene.session)).text).hasSuffix("Delete the user and create them again."))
        #expect(text(try #require(form.outcome(in: mayNot)).text).hasSuffix("Somebody who may delete users has to delete them. After that you can create them again."))
    }

    /// The choice on screen can be another one by now.
    @Test func theNoticeIsAboutWhatWasSent() async throws {
        let scene = try await scene()
        let (form, sheets) = try await form(scene)
        scene.server.fail(createInvite, URLError(.networkConnectionLost))
        scene.server.fail("GET /api/users/invites", URLError(.notConnectedToInternet), after: createInvite)
        await form.save()
        form.way = .password
        #expect(text(form.noticeTitle) == "The invite may have been created")
        await form.save()
        #expect(scene.writes == [createInvite])
        sheets.sheet = nil
        #expect(sheets.report.map(text) == "The invite may have been created")
    }

    @Test func anUnkeptDashboardAddressOnlyMattersForALink() async throws {
        let scene = try await scene()
        let (form, _) = try await form(scene)
        scene.peers.app.keychain.fail { call, _ in call == .add || call == .update ? errSecInteractionNotAllowed : nil }
        form.dashboard.text = "dash.example.com"
        await form.save()
        #expect(scene.writes.isEmpty)
        #expect(form.noticeSentences.map(text) == ["This device could not keep the address of the dashboard, so Carnelian sent nothing. Try again."])
        form.way = .password
        #expect(!form.hasNotice)
        // By now something was sent, so the old sentence is wrong for a link, too.
        scene.server.answer(createUser, 409, #"{"message":"taken","code":409}"#)
        await form.save()
        form.way = .link
        #expect(!form.dashboard.isNotStored)
    }

    @Test func aServiceUserFromBeforeIsNotTheNewOne() async throws {
        let scene = try await scene()
        scene.show(meText, userText("s-old", name: "Kim", isService: true))
        let (form, _) = try await form(scene, isServiceUser: true)
        scene.server.fail(createUser, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.saved == .notThere)
        scene.show(meText, userText("s-old", name: "Kim", isService: true), userText("s-new", name: "Kim", isService: true))
        await form.save()
        guard case .found(let user, _)? = form.ending else { Issue.record("not found"); return }
        #expect(user.id == "s-new")
        #expect(scene.writes.count == 1)
        #expect(text(try #require(form.outcome(in: scene.session)).text) == "The server did not confirm the new user. Kim is in the list now and may be the one, if nobody else created them meanwhile.")
    }

    /// Not the one that was just sent, so nobody is told to renew it.
    @Test(arguments: [true, false]) func anInviteFromBeforeIsAlreadyThere(_ isKnownToTheForm: Bool) async throws {
        let scene = try await scene()
        let old = "[\(inviteText(email: "KIM@new.example"))]"
        if isKnownToTheForm { scene.server.answer("GET /api/users/invites", 200, old) }
        let (form, _) = try await form(scene)
        // A colleague was faster.
        if !isKnownToTheForm { scene.server.answer("GET /api/users/invites", 200, old) }
        scene.server.fail(createInvite, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.ending == nil)
        #expect(form.saved == .taken)
        #expect(text(form.noticeTitle) == "There is an invite for this address already")
        #expect(form.noticeSentences.map(text) == ["The server did not confirm a new invite. One for this address was in the list before you tried."])
        #expect(scene.writes == [createInvite])
        // Another address is a new attempt.
        form.email = "lee@new.example"
        await form.save()
        #expect(form.saved == .notThere)
        #expect(scene.writes == [createInvite, createInvite])
    }

    /// The list of the form can be minutes old.
    @Test func aUserWhoCameWhileTheFormWasOpenIsNotTheNewOne() async throws {
        let scene = try await scene()
        let (form, _) = try await form(scene)
        form.way = .password
        scene.show(meText, newUserText(password: nil))
        scene.server.fail(createUser, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.ending == nil)
        #expect(form.saved == .taken)
    }

    /// Without knowing who was there before, nobody could tell afterwards.
    @Test(arguments: [true, false]) func withoutTheListFromBeforeNothingIsSent(_ isInvite: Bool) async throws {
        let scene = try await scene()
        let (form, _) = try await form(scene)
        form.way = isInvite ? .link : .password
        form.autoGroupIDs = ["g-lab"]
        scene.server.answer(isInvite ? "GET /api/users/invites" : "GET /api/users", 200, "5")
        await form.save()
        #expect(scene.writes.isEmpty)
        #expect(form.saved == .nothing)
        #expect(form.problem == .unexpectedResponse)
        #expect(text(form.noticeTitle) == (isInvite ? "The invite was not created" : "The user was not created"))
        // The groups are not to blame.
        #expect(form.noticeSentences.map(text) == [text(APIError.unexpectedResponse.reasonForInvites.text)])
        #expect(form.autoGroupIDs == ["g-lab"])
        #expect(form.canSave)
    }

    @Test(arguments: [true, false]) func withoutAFreshListThereIsNoForm(_ isServiceUser: Bool) async throws {
        let scene = try await scene()
        #expect(scene.users.list != nil)
        scene.server.answer("GET /api/users", 500)
        let sheets = UserSheets(users: scene.users, groups: scene.groups, session: scene.session)
        await sheets.startNew(isServiceUser: isServiceUser, scene.session)
        #expect(sheets.sheet == nil)
        #expect(!sheets.isPreparing)
        #expect(scene.users.problem != nil)
        // The list says why, and VoiceOver reads it.
        #expect(sheets.noticeCount == 1)
    }

    // MARK: One sheet at a time

    /// iOS took the page of a link away, and it comes back while the next form gets ready.
    @Test func aNewFormDoesNotReplaceALinkThatCameBack() async throws {
        let scene = try await scene()
        scene.server.answer(createInvite, 200, inviteText(token: "nbi_made-up"))
        let (form, sheets) = try await form(scene)
        await form.save()
        sheets.sheet = nil
        let gate = Gate()
        gate.close()
        scene.server.hold("GET /api/users", at: gate)
        let start = Task { await sheets.startNew(isServiceUser: false, scene.session) }
        await gate.waitForArrival()
        sheets.sheetGone()
        #expect(sheets.sheet?.secret != nil)
        gate.open()
        await start.value
        #expect(sheets.sheet?.secret?.text?.hasSuffix("nbi_made-up") == true)
        sheets.sheet?.secret?.close()
    }

    @Test func theInvitesDoNotOpenWhileAFormGetsReady() async throws {
        let scene = try await scene()
        let sheets = UserSheets(users: scene.users, groups: scene.groups, session: scene.session)
        let gate = Gate()
        gate.close()
        scene.server.hold("GET /api/users", at: gate)
        let start = Task { await sheets.startNew(isServiceUser: false, scene.session) }
        await gate.waitForArrival()
        sheets.openInvites(scene.session)
        #expect(sheets.sheet == nil)
        gate.open()
        await start.value
        guard case .new? = sheets.sheet else { Issue.record("no form"); return }
    }

    /// The page of a link is on its way off the screen, and nobody knows yet that it has to come back.
    @Test func startNewWaitsForAPageThatComesBack() async throws {
        let scene = try await scene()
        scene.server.answer(createInvite, 200, inviteText(token: "nbi_made-up"))
        let (form, sheets) = try await form(scene)
        await form.save()
        sheets.sheet = nil
        await sheets.startNew(isServiceUser: false, scene.session)
        #expect(sheets.sheet == nil)
        sheets.openInvites(scene.session)
        #expect(sheets.sheet == nil)
        sheets.sheetGone()
        #expect(sheets.sheet?.secret?.text?.hasSuffix("nbi_made-up") == true)
        // Once somebody has seen it, a new form opens again.
        sheets.sheet?.secret?.close()
        sheets.sheet = nil
        sheets.sheetGone()
        await sheets.startNew(isServiceUser: false, scene.session)
        guard case .new? = sheets.sheet else { Issue.record("no form"); return }
    }

    /// The entry that could not be read may be the invite or the user whose secret is lost.
    @Test(arguments: [true, false]) func anUnreadableEntryDoesNotHideALostSecret(_ isInvite: Bool) async throws {
        let scene = try await scene(), session = scene.session
        let kind = isInvite ? ShownSecret.Kind.inviteLink(email: "kim@new.example", expiresAt: nil) : .password(email: "kim@new.example")
        do { session.reads.watch(ShownSecret(Secret("made-up"), kind: kind), as: UnseenSecret(id: "lost", name: "kim@new.example", kind: kind)) }
        let sheets = UserSheets(users: scene.users, groups: scene.groups, session: session)
        for (extra, isNamed) in [(#",{"name":"broken"}"#, true), ("", false)] {
            scene.server.answer("GET /api/users", 200, "[\(meText)\(extra)]")
            scene.server.answer("GET /api/users/invites", 200, "[\(inviteText("i-other"))\(extra)]")
            await scene.users.load()
            await sheets.invites.load()
            #expect((isInvite ? sheets.invites.list?.skipped : scene.users.list?.skipped) == (isNamed ? 1 : 0))
            #expect(sheets.unseen(session).map(\.id) == (isNamed ? ["lost"] : []))
        }
    }

    // MARK: Lock

    @Test(arguments: [true, false]) func aSecretThatCameDuringALockLeavesANote(_ isInvite: Bool) async throws {
        let scene = try await scene()
        let line = isInvite ? createInvite : createUser
        scene.server.answer(line, 200, isInvite ? inviteText(token: "nbi_late") : newUserText(password: "late-pass"))
        let gate = Gate()
        gate.close()
        scene.server.hold(line, at: gate)
        let (form, _) = try await form(scene)
        form.way = isInvite ? .link : .password
        let saving = Task { await form.save() }
        await gate.waitForArrival()
        scene.peers.model.lock()
        gate.open()
        await saving.value
        #expect(secret(form) != nil)
        #expect(secret(form)?.text == nil)
        #expect(scene.peers.app.changes.note == ConfirmedChanges.Note(change: .secret, isDone: true))
        let note = try #require(scene.peers.app.changes.note)
        #expect(!text(ChangeNoteView(note: note).text).contains("late"))
    }

    @Test func aSecretThatWasSeenLeavesNoNote() async throws {
        let scene = try await scene()
        scene.server.answer(createInvite, 200, inviteText(token: "nbi_seen"))
        let (form, _) = try await form(scene)
        await form.save()
        #expect(secret(form)?.text != nil)
        scene.peers.model.lock()
        #expect(secret(form)?.text == nil)
        #expect(scene.peers.app.changes.note == nil)
    }

    // MARK: Service users and rights

    @Test func aServiceUserNeedsOnlyNameAndRole() async throws {
        let scene = try await scene()
        scene.server.answer(createUser, 200, userText("s-new", name: "Kim", role: "admin", isService: true))
        let (form, _) = try await form(scene, isServiceUser: true)
        form.role = "admin"
        await form.save()
        guard case .created(let user)? = form.ending else { Issue.record("not created"); return }
        #expect(user.id == "s-new")
        let body = try scene.body(createUser)
        #expect(body["is_service_user"] == .bool(true))
        #expect(body["role"] == .string("admin"))
        #expect(body["email"] == nil)
    }

    @Test func whoMayNotCreateGetsNoForm() async throws {
        let scene = try await scene()
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        let session = try scene.peers.session
        let sheets = UserSheets(users: scene.users, groups: scene.groups, session: scene.session)
        await sheets.startNew(isServiceUser: false, session)
        #expect(sheets.sheet == nil)
    }
}
