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
        case .userWithoutPassword(let user)?: #expect(!isInvite && user.id == "u-new")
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

    @Test func withoutAListNothingIsSentAgain() async throws {
        let scene = try await scene()
        let (form, sheets) = try await form(scene)
        scene.server.fail(createInvite, URLError(.networkConnectionLost))
        scene.server.fail("GET /api/users/invites", URLError(.notConnectedToInternet))
        await form.save()
        #expect(form.saved == .unknown)
        #expect(text(form.noticeTitle) == "The invite may have been created")
        await form.save()
        #expect(scene.writes.count == 1)
        // Whoever gives up still hears about it.
        sheets.sheet = nil
        #expect(sheets.report.map(text) == "The invite may have been created")
        #expect(sheets.noticeCount == 1)
        await scene.users.load()
        #expect(sheets.report == nil)
    }

    /// The choice on screen can be another one by now.
    @Test func theNoticeIsAboutWhatWasSent() async throws {
        let scene = try await scene()
        let (form, sheets) = try await form(scene)
        scene.server.fail(createInvite, URLError(.networkConnectionLost))
        scene.server.fail("GET /api/users/invites", URLError(.notConnectedToInternet))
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
        guard case .found(let user)? = form.ending else { Issue.record("not found"); return }
        #expect(user.id == "s-new")
        #expect(scene.writes.count == 1)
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
