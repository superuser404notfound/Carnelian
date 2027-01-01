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

    private func form(_ scene: UserScene, isServiceUser: Bool = false, filled: Bool = true, sheets: UserSheets? = nil) async throws -> (NewUserModel, UserSheets) {
        let sheets = sheets ?? UserSheets(users: scene.users, groups: scene.groups)
        await sheets.startNew(isServiceUser: isServiceUser, scene.session)
        guard case .new(let form)? = sheets.sheet else { throw APIError.unexpectedResponse }
        if filled {
            form.name = " Kim "
            if !isServiceUser { form.email = " kim@new.example " }
        }
        return (form, sheets)
    }

    private func secret(_ form: NewUserModel) -> ShownSecret? { if case .secret(let secret, _)? = form.ending { secret } else { nil } }

    /// What the list says after the form was closed, one entry for each notice.
    private func reports(_ sheets: UserSheets, _ scene: UserScene) -> [[String]] {
        sheets.reports(in: scene.session).map { [text($0.title)] + $0.sentences.map(text) }
    }
    private func titles(_ sheets: UserSheets, _ scene: UserScene) -> [String] { reports(sheets, scene).map { $0[0] } }

    /// The form after a first attempt for Kim that the server did not confirm, and that is not in the list.
    private func lostForm(_ scene: UserScene, _ made: Made) async throws -> (NewUserModel, UserSheets) {
        let (form, sheets) = try await form(scene, isServiceUser: made == .serviceUser)
        if made == .password { form.way = .password }
        scene.server.fail(made.line, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.saved == .notThere)
        scene.server.stopFailing(made.line)
        return (form, sheets)
    }

    private func enterLee(_ form: NewUserModel) { (form.name, form.email) = ("Lee", form.isServiceUser ? "" : "lee@new.example") }

    /// The first one was only slow.
    private func kimArrives(_ scene: UserScene, _ made: Made, onceSent line: String? = nil) {
        let body = made == .invite ? "[\(inviteText())]" : "[\(meText),\(made.kim)]"
        if let line { scene.server.answer(made.list, 200, body, onceSent: line) } else { scene.server.answer(made.list, 200, body) }
    }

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
        #expect(text(form.noticeTitle) == "The invite is not in the list so far")
        // It came through after all, only late. The second try looks before it sends.
        scene.server.answer("GET /api/users/invites", 200, "[\(inviteText())]")
        await form.save()
        guard case .inviteWithoutLink? = form.ending else { Issue.record("sent twice"); return }
        #expect(scene.writes.count == 1)
    }

    enum Made: CaseIterable {
        case serviceUser, invite, password

        var isInvite: Bool { self == .invite }
        var line: String { isInvite ? "POST /api/users/invites" : "POST /api/users" }
        var list: String { isInvite ? "GET /api/users/invites" : "GET /api/users" }
        var kim: String { self == .serviceUser ? userText("u-new", name: "Kim", isService: true) : isInvite ? inviteText() : newUserText(password: nil) }
        /// What the server answers when it makes Lee.
        var lee: String {
            switch self {
            case .serviceUser: userText("u-lee", name: "Lee", isService: true)
            case .invite: inviteText("i-lee", email: "lee@new.example", token: "nbi_made-up")
            case .password: userText("u-lee", name: "Lee").replacing("u-lee@example.com", with: "lee@new.example").replacing(#""role""#, with: #""password":"made-up-pass","role""#)
            }
        }
        var mayExist: String { isInvite ? "The invite may have been created" : "The user may have been created" }
        /// How the notice in the list calls them.
        var about: String { self == .serviceUser ? "This is about Kim." : "This is about kim@new.example." }
    }

    private static let latestFailed = "The latest attempt did not work."
    private static let refusal = text(APIError.rejected(message: "no").reasonForInvites.text)

    /// The page is about Kim, in place of the form.
    private func expectKim(_ form: NewUserModel, _ made: Made) {
        switch form.ending {
        case .inviteWithoutLink(let email)?: #expect(made.isInvite && email == "kim@new.example")
        case .found(let user, let mayHavePassword)?: #expect(!made.isInvite && user.id == "u-new" && mayHavePassword == (made == .password))
        default: Issue.record("The form does not say that the first one arrived")
        }
    }

    /// The clear no is only about the second one, also if that is about somebody else.
    @Test(arguments: Made.allCases, [true, false]) func aRefusalDoesNotSettleTheAttemptBefore(_ made: Made, _ isSomebodyElse: Bool) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, made)
        scene.server.answer(made.line, 422, #"{"message":"no"}"#)
        if isSomebodyElse { enterLee(form) }
        await form.save()
        #expect(scene.writes == [made.line, made.line] && form.saved == .notThere && form.canSave)
        #expect(text(form.noticeTitle) == (made.isInvite ? "The invite is not in the list so far" : "The user is not in the list so far"))
        #expect(form.noticeSentences.map(text) == [
            "The server did not confirm it. A slow server can still create it, so Carnelian checks the list first if you save again.",
            Self.latestFailed, Self.refusal,
        ])
        #expect(form.quote == "“no”")
        kimArrives(scene, made)
        await form.save()
        #expect(scene.writes == [made.line, made.line])
        expectKim(form, made)
        // The form with Lee is gone, and Kim's page is no answer to that.
        let page = text(try #require(form.outcome(in: scene.session)).text), lee = made == .serviceUser ? "Lee" : "lee@new.example"
        #expect(page.contains("sent nothing for \(lee)") == isSomebodyElse)
        sheets.sheet = nil
        #expect(reports(sheets, scene).isEmpty)
    }

    /// A refusal because of the address is the very case in which the first one has arrived.
    @Test(arguments: Made.allCases, [true, false]) func anArrivalDuringTheRefusalIsFound(_ made: Made, _ isSomebodyElse: Bool) async throws {
        let scene = try await scene()
        let (form, _) = try await lostForm(scene, made)
        scene.server.answer(made.line, 409, #"{"message":"no"}"#)
        kimArrives(scene, made, onceSent: made.line)
        if isSomebodyElse { enterLee(form) }
        await form.save()
        #expect(scene.writes == [made.line, made.line])
        expectKim(form, made)
        let page = text(try #require(form.outcome(in: scene.session)).text), lee = made == .serviceUser ? "Lee" : "lee@new.example"
        #expect(page.contains(isSomebodyElse ? "The latest attempt, for \(lee), did not work." : Self.latestFailed))
        #expect(page.contains(text(try #require(form.problem).reasonForInvites.text)) && page.hasSuffix("“no”"))
    }

    @Test(arguments: Made.allCases) func aRefusalWithoutAListAfterwardsLeavesItOpen(_ made: Made) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, made)
        scene.server.answer(made.line, 422, #"{"message":"no"}"#)
        scene.server.answer(made.list, 500, onceSent: made.line)
        await form.save()
        #expect(form.saved == .unknown && form.ending == nil)
        #expect(text(form.noticeTitle) == made.mayExist)
        #expect(form.noticeSentences.map(text).suffix(2) == [Self.latestFailed, Self.refusal] && form.quote == "“no”")
        sheets.sheet = nil
        #expect(titles(sheets, scene) == [made.mayExist])
    }

    /// Between the look and the second try there is one more list, and the first one is in that.
    @Test(arguments: Made.allCases, [true, false]) func anArrivalRightBeforeTheSecondTryStopsIt(_ made: Made, _ isReadable: Bool) async throws {
        let scene = try await scene()
        let (form, _) = try await lostForm(scene, made)
        scene.server.answer(made.line, 200, made.lee)
        let gate = Gate()
        gate.close()
        scene.server.hold(made.list, at: gate)
        let saving = Task { await form.save() }
        // This answer is picked already, and only the next one has something new.
        await gate.waitForArrival()
        if isReadable { kimArrives(scene, made) } else { scene.server.answer(made.list, 200, "[5]") }
        gate.open()
        await saving.value
        #expect(scene.writes == [made.line])
        if isReadable { expectKim(form, made) } else { #expect(form.saved == .unknown && form.ending == nil) }
    }

    /// The page of a new user closes the form before the list after it has loaded.
    @Test(arguments: Made.allCases, [true, false]) func aSuccessDoesNotHideTheAttemptBefore(_ made: Made, _ arrives: Bool) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, made)
        enterLee(form)
        scene.server.answer(made.line, 200, made.lee)
        let (sending, listing) = (Gate(), Gate())
        sending.close()
        listing.close()
        scene.server.hold(made.line, at: sending)
        let saving = Task { await form.save() }
        await sending.waitForArrival()
        scene.server.hold(made.list, at: listing)
        if arrives { kimArrives(scene, made) }
        sending.open()
        await listing.waitForArrival()
        #expect(form.ending != nil)
        secret(form)?.close()
        sheets.sheet = nil
        #expect(sheets.noticeCount == 1 && titles(sheets, scene) == [made.mayExist])
        listing.open()
        await saving.value
        let report = try #require(reports(sheets, scene).first)
        if arrives {
            #expect(report[0] == (made.isInvite ? "The link did not arrive" : "The user may have been created") && report[1].contains("is in the list now"))
        } else {
            #expect(report[0] == made.mayExist && report[1] == made.about && report[2].contains("has no new one so far"))
        }
        #expect(sheets.noticeCount == (arrives ? 2 : 1))
    }

    private func load(_ made: Made, _ sheets: UserSheets, _ scene: UserScene) async {
        if made.isInvite { await sheets.invites.load() } else { await scene.users.load() }
    }

    private func isKimThere(_ report: [String]) -> Bool { report[0] != "The invite may have been created" && ["may be this new user", "may be the one"].contains { report[1].contains("is in the list now and \($0)") } }

    /// The page of the new user opens right after the form and loads the list. Nobody has read the notice by then.
    @Test(arguments: [Made.serviceUser, .password], [true, false]) func theNewUsersPageLeavesTheNotice(_ made: Made, _ arrives: Bool) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, made)
        enterLee(form)
        scene.server.answer(made.line, 200, made.lee)
        scene.show(meText, made.lee)
        await form.save()
        secret(form)?.close()
        sheets.sheet = nil
        #expect(titles(sheets, scene) == [made.mayExist])
        if arrives { scene.show(meText, made.lee, made.kim) }
        await scene.page("u-lee").refresh()
        var report = try #require(reports(sheets, scene).first)
        #expect(arrives ? isKimThere(report) : report[1] == made.about)
        #expect(sheets.noticeCount == (arrives ? 2 : 1))
        // It stays for whoever reads it later, and is not news twice.
        scene.show(meText, made.lee, made.kim)
        for _ in 1...2 { await scene.users.load() }
        report = try #require(reports(sheets, scene).first)
        #expect(isKimThere(report) && reports(sheets, scene).count == 1 && sheets.noticeCount == 2)
        // Gone once they are, and not open again.
        scene.show(meText, made.lee)
        await scene.users.load()
        #expect(reports(sheets, scene).isEmpty)
    }

    /// Two are lost and one turns up. The button on its page opens what loads the list.
    @Test(arguments: Made.allCases, [true, false]) func thePageOfOneLeavesTheNoticeAboutTheOther(_ made: Made, _ arrives: Bool) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, made)
        enterLee(form)
        scene.server.fail(made.line, URLError(.networkConnectionLost))
        await form.save()
        kimArrives(scene, made)
        await form.save()
        expectKim(form, made)
        if arrives { scene.server.answer(made.list, 200, made.isInvite ? "[\(inviteText()),\(made.lee)]" : "[\(meText),\(made.kim),\(made.lee)]") }
        if made.isInvite {
            sheets.openInvites(scene.session)
            guard case .invites(let invites)? = sheets.sheet else { Issue.record("no invites"); return }
            await invites.refresh()
        }
        sheets.sheet = nil
        if !made.isInvite { await scene.page("u-new").refresh() }
        let report = try #require(reports(sheets, scene).first)
        #expect(reports(sheets, scene).count == 1)
        let lee = made == .serviceUser ? "Lee" : "lee@new.example"
        #expect(arrives ? isKimThere(report) && report[1].contains(made.isInvite ? lee : "Lee") : report[1] == "This is about \(lee).")
    }

    /// The list of users goes with its area, like on the way to the peers and back.
    @Test(arguments: Made.allCases) func anotherAreaLeavesTheNotice(_ made: Made) async throws {
        let scene = try await scene()
        let (_, old) = try await lostForm(scene, made)
        old.sheet = nil
        let sheets = UserSheets(users: scene.users, groups: scene.groups)
        #expect(titles(sheets, scene) == [made.mayExist])
        kimArrives(scene, made)
        await load(made, sheets, scene)
        #expect(reports(sheets, scene).first.map(isKimThere) == true)
    }

    /// What a later form has made itself is not the lost one.
    @Test(arguments: Made.allCases) func theOneOfALaterFormIsNotTheLostOne(_ made: Made) async throws {
        let scene = try await scene()
        let (_, sheets) = try await lostForm(scene, made)
        sheets.sheet = nil
        let (form, _) = try await form(scene, isServiceUser: made == .serviceUser, sheets: sheets)
        if made == .password { form.way = .password }
        scene.server.answer(made.line, 200, made == .invite ? inviteText(token: "nbi_made-up") : made == .password ? newUserText(password: "made-up-pass") : made.kim)
        kimArrives(scene, made, onceSent: made.line)
        await form.save()
        secret(form)?.close()
        sheets.sheet = nil
        // An address is there only once. A name is not, so the first one can still come.
        #expect(reports(sheets, scene).map { $0[1] } == (made == .serviceUser ? ["This is about Kim."] : []))
    }

    /// The form that is open says it, and the notice of the one before goes.
    @Test(arguments: [Made.invite, .password]) func theOpenFormComesFirst(_ made: Made) async throws {
        let scene = try await scene()
        let (_, sheets) = try await lostForm(scene, made)
        sheets.sheet = nil
        let (form, _) = try await form(scene, sheets: sheets)
        if made == .password { form.way = .password }
        scene.server.fail(made.line, URLError(.networkConnectionLost))
        kimArrives(scene, made, onceSent: made.line)
        await form.save()
        expectKim(form, made)
        sheets.sheet = nil
        #expect(reports(sheets, scene).isEmpty)
    }

    /// The first one turned up before the second try of a later form, so that one was most likely refused.
    @Test func whatWasThereBeforeTheLaterFormIsTaken() async throws {
        let scene = try await scene()
        let (_, sheets) = try await lostForm(scene, .password)
        sheets.sheet = nil
        kimArrives(scene, .password)
        let (form, _) = try await form(scene, sheets: sheets)
        form.way = .password
        scene.server.fail(createUser, URLError(.networkConnectionLost))
        await form.save()
        #expect(form.saved == .taken && form.ending == nil)
    }

    /// With an entry that cannot be read, a list does not prove that somebody is gone. The one who deleted them knows.
    @Test(arguments: Made.allCases) func aDeletedOneIsNotInTheListAnyMore(_ made: Made) async throws {
        let scene = try await scene()
        let (_, sheets) = try await lostForm(scene, made)
        sheets.sheet = nil
        kimArrives(scene, made)
        await load(made, sheets, scene)
        #expect(reports(sheets, scene).first.map(isKimThere) == true)
        if made.isInvite { sheets.invites.forget("i-kim") } else { scene.users.forget("u-new") }
        scene.server.answer(made.list, 200, "[5]")
        await load(made, sheets, scene)
        #expect(reports(sheets, scene).isEmpty)
    }

    enum Answer: CaseIterable { case confirmed, none, refused }

    /// A list can have the new one before its own answer comes, and until then it would look like the one of the form before.
    @Test(arguments: Made.allCases, Answer.allCases) func aRequestThatIsOutIsNotTakenForTheLostOne(_ made: Made, _ answer: Answer) async throws {
        let scene = try await scene()
        let (_, sheets) = try await lostForm(scene, made)
        sheets.sheet = nil
        let (form, _) = try await form(scene, isServiceUser: made == .serviceUser, sheets: sheets)
        if made == .password { form.way = .password }
        switch answer {
        case .confirmed: scene.server.answer(made.line, 200, made == .invite ? inviteText(token: "nbi_made-up") : made == .password ? newUserText(password: "made-up-pass") : made.kim)
        case .none: scene.server.answer(made.line, 500)
        case .refused: scene.server.answer(made.line, 409, #"{"message":"no"}"#)
        }
        let gate = Gate()
        gate.close()
        scene.server.hold(made.line, at: gate)
        let saving = Task { await form.save() }
        await gate.waitForArrival()
        kimArrives(scene, made)
        await load(made, sheets, scene)
        #expect(reports(sheets, scene).map { $0[1] } == [made.about] && sheets.noticeCount == 1)
        gate.open()
        await saving.value
        switch answer {
        case .confirmed:
            #expect(form.ending != nil)
            secret(form)?.close()
        case .none: expectKim(form, made)
        case .refused: #expect(form.ending == nil && text(form.noticeTitle) == (made.isInvite ? "The invite was not created" : "The user was not created"))
        }
        sheets.sheet = nil
        let left = reports(sheets, scene)
        if answer == .refused {
            // Then it was the first one.
            #expect(left.count == 1 && left.first.map(isKimThere) == true)
        } else {
            // A name can come twice, so the first one can still come.
            #expect(left.map { $0[1] } == (made == .serviceUser ? [made.about] : []))
        }
    }

    /// A list came while the request was out and could not settle the one before. If none comes after the answer, nobody knows.
    @Test(arguments: Made.allCases, Answer.allCases) func withoutAListAfterTheAnswerTheOneBeforeIsOpen(_ made: Made, _ answer: Answer) async throws {
        let scene = try await scene()
        let (_, sheets) = try await lostForm(scene, made)
        sheets.sheet = nil
        #expect(reports(sheets, scene).first?.last?.contains("has no new one so far") == true)
        let (form, _) = try await form(scene, isServiceUser: made == .serviceUser, sheets: sheets)
        if made == .password { form.way = .password }
        switch answer {
        case .confirmed: scene.server.answer(made.line, 200, made == .invite ? inviteText(token: "nbi_made-up") : made == .password ? newUserText(password: "made-up-pass") : made.kim)
        case .none: scene.server.answer(made.line, 500)
        case .refused: scene.server.answer(made.line, 409, #"{"message":"no"}"#)
        }
        let gate = Gate()
        gate.close()
        scene.server.hold(made.line, at: gate)
        let saving = Task { await form.save() }
        await gate.waitForArrival()
        kimArrives(scene, made)
        await load(made, sheets, scene)
        scene.server.fail(made.list, URLError(.networkConnectionLost))
        gate.open()
        await saving.value
        secret(form)?.close()
        sheets.sheet = nil
        let left = reports(sheets, scene)
        #expect(left.count == 1 && left.first?.last?.contains("could not find out whether it worked") == true)
    }

    /// The server confirmed Kim without the password, and the list has to say that the Kim of the form before is settled.
    @Test func aUserWithoutAPasswordSettlesTheOneBefore() async throws {
        let scene = try await scene()
        let (_, sheets) = try await lostForm(scene, .password)
        sheets.sheet = nil
        let (form, _) = try await form(scene, sheets: sheets)
        form.way = .password
        scene.server.answer(createUser, 200, newUserText(password: nil))
        kimArrives(scene, .password, onceSent: createUser)
        await form.save()
        guard case .userWithoutPassword? = form.ending else { Issue.record("The form does not say that the password is lost"); return }
        sheets.sheet = nil
        #expect(reports(sheets, scene).isEmpty)
    }

    /// Somebody else deleted the one that had turned up. An entry that cannot be read could still be it.
    @Test(arguments: Made.allCases, [true, false]) func oneThatIsGoneAgainIsNotSaidInTheForm(_ made: Made, _ isReadable: Bool) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, made)
        kimArrives(scene, made)
        await load(made, sheets, scene)
        #expect(form.saved == .found)
        scene.server.answer(made.list, 200, isReadable ? made.isInvite ? "[]" : "[\(meText)]" : "[5]")
        await load(made, sheets, scene)
        #expect(form.saved == (isReadable ? .nothing : .found) && form.hasNotice == !isReadable)
        guard isReadable else { return }
        // It is settled, so the next try is a new one.
        enterLee(form)
        scene.server.answer(made.line, 200, made.lee)
        await form.save()
        #expect(scene.writes.count == 2 && form.outcome(in: scene.session) == nil)
        secret(form)?.close()
    }

    /// A list loads behind the form. What it has is said in the form, and the next try finds it.
    @Test(arguments: Made.allCases) func anArrivalBehindTheFormIsSaidThere(_ made: Made) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, made)
        kimArrives(scene, made)
        await load(made, sheets, scene)
        #expect(form.hasNotice && form.ending == nil && text(form.noticeTitle) == made.mayExist)
        #expect(form.noticeSentences.count == 1 && form.noticeSentences.first.map(text)?.contains("is in the list now and may be \(made.isInvite ? "the one" : "this new user")") == true)
        enterLee(form)
        await form.save()
        #expect(scene.writes.count == 1)
        expectKim(form, made)
        #expect(text(try #require(form.outcome(in: scene.session)).text).contains("sent nothing for \(made == .serviceUser ? "Lee" : "lee@new.example")"))
    }

    @Test(arguments: Made.allCases, [true, false]) func anArrivalBehindARefusedTryIsSaid(_ made: Made, _ isSomebodyElse: Bool) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, made)
        if isSomebodyElse { enterLee(form) }
        scene.server.answer(made.line, 409, #"{"message":"no"}"#)
        let gate = Gate()
        gate.close()
        scene.server.hold(made.line, at: gate)
        let saving = Task { await form.save() }
        await gate.waitForArrival()
        kimArrives(scene, made)
        await load(made, sheets, scene)
        gate.open()
        await saving.value
        #expect(scene.writes.count == 2)
        expectKim(form, made)
        #expect(text(try #require(form.outcome(in: scene.session)).text).contains(isSomebodyElse ? "The latest attempt, for " : Self.latestFailed))
    }

    /// The first look does not have Kim yet, the list right before sending does. The page behind the button needs them too.
    @Test(arguments: Made.allCases) func whoTurnsUpRightBeforeSendingIsInTheList(_ made: Made) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, made)
        let gate = Gate()
        gate.close()
        scene.server.hold(made.list, at: gate)
        let saving = Task { await form.save() }
        await gate.waitForArrival()
        kimArrives(scene, made)
        gate.open()
        await saving.value
        expectKim(form, made)
        #expect(scene.writes.count == 1)
        #expect(made.isInvite ? sheets.invites.list?.has("i-kim") == true : form.user("u-new") != nil)
    }

    /// Only the list right before sending has Kim of the form before, and after the no for Lee no other list follows.
    @Test(arguments: Made.allCases) func whoTurnsUpBeforeARefusalOfAnotherFormIsSaid(_ made: Made) async throws {
        let scene = try await scene()
        let (_, sheets) = try await lostForm(scene, made)
        sheets.sheet = nil
        let (form, _) = try await form(scene, isServiceUser: made == .serviceUser, sheets: sheets)
        if made == .password { form.way = .password }
        enterLee(form)
        kimArrives(scene, made)
        scene.server.answer(made.line, 409, #"{"message":"no"}"#)
        await form.save()
        #expect(form.ending == nil && scene.writes.count == 2)
        sheets.sheet = nil
        let left = reports(sheets, scene)
        #expect(left.count == 1 && left.first.map(isKimThere) == true)
    }

    /// The way that counts is the one from when the user saved.
    @Test(arguments: [true, false]) func aWayChosenWhileItSavesDoesNotCount(_ hasLost: Bool) async throws {
        let scene = try await scene()
        let form = hasLost ? try await lostForm(scene, .invite).0 : try await form(scene).0
        let before = scene.writes.count
        scene.server.answer(createInvite, 200, inviteText(token: "nbi_made-up"))
        scene.server.answer(createUser, 200, newUserText(password: "made-up-pass"))
        let gate = Gate()
        gate.close()
        scene.server.hold("GET /api/users/invites", at: gate)
        let saving = Task { await form.save() }
        await gate.waitForArrival()
        form.way = .password
        gate.open()
        await saving.value
        #expect(scene.writes.dropFirst(before) == [createInvite])
        #expect(secret(form)?.text?.contains("nbi_made-up") == true)
        secret(form)?.close()
    }

    /// The advice was to renew it, and now somebody has a link.
    @Test func aRenewedInviteIsNotLostAnyMore() async throws {
        let scene = try await scene()
        let (_, sheets) = try await lostForm(scene, .invite)
        sheets.sheet = nil
        kimArrives(scene, .invite)
        sheets.openInvites(scene.session)
        guard case .invites(let invites)? = sheets.sheet else { Issue.record("no invites"); return }
        await invites.refresh()
        #expect(reports(sheets, scene).first.map(isKimThere) == true)
        scene.server.answer("POST /api/users/invites/i-kim/regenerate", 200, #"{"invite_token":"nbi_new","invite_expires_at":"2099-01-02T03:04:05Z"}"#)
        let invite = try #require(invites.visible?.first)
        await (try #require(invites.warning(for: .renew, invite))).perform()
        #expect(invites.secret != nil && reports(sheets, scene).isEmpty)
        invites.secret?.close()
    }

    /// Names can come twice, so each attempt can have made one.
    @Test(arguments: [1, 2]) func aServiceUserLostTwiceIsCountedTwice(_ arrivals: Int) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, .serviceUser)
        scene.server.fail(createUser, URLError(.networkConnectionLost))
        await form.save()
        #expect(scene.writes.count == 2)
        let both = [userText("s-1", name: "Kim", isService: true), userText("s-2", name: "Kim", isService: true)]
        scene.server.answer("GET /api/users", 200, "[\(([meText] + both.prefix(arrivals)).joined(separator: ","))]")
        await form.save()
        guard case .found? = form.ending else { Issue.record("not found"); return }
        sheets.sheet = nil
        let report = try #require(reports(sheets, scene).first)
        #expect(reports(sheets, scene).count == 1 && report[0] == "The user may have been created")
        #expect(report[1] == (arrivals == 2
            ? "The server did not confirm the new user. Kim is in the list now and may be this new user, if nobody else created the user meanwhile." : "This is about Kim."))
    }

    /// An address is there only once, so nothing is left to say about the attempt before.
    @Test(arguments: [Made.invite, .password]) func anAddressLostTwiceIsSettledOnce(_ made: Made) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, made)
        scene.server.fail(made.line, URLError(.networkConnectionLost))
        await form.save()
        #expect(scene.writes.count == 2)
        kimArrives(scene, made)
        await form.save()
        expectKim(form, made)
        sheets.sheet = nil
        #expect(reports(sheets, scene).isEmpty)
    }

    @Test(arguments: Made.allCases) func closingAfterARefusalLeavesTheNotice(_ made: Made) async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, made)
        scene.server.answer(made.line, 422, #"{"message":"no"}"#)
        await form.save()
        sheets.sheet = nil
        #expect(sheets.noticeCount == 1)
        // The form had looked, and it was not there.
        #expect(reports(sheets, scene) == [[
            made.mayExist, made.about,
            "The server did not confirm it, and the list has no new one so far. A slow server can still create it, so load the lists of users and invites again before you try once more.",
        ]])
    }

    /// One for the address was there before, so it is not the new one.
    @Test(arguments: [Made.invite, .password]) func closingWithAnOlderOneLeavesTheNotice(_ made: Made) async throws {
        let scene = try await scene()
        let (form, sheets) = try await form(scene)
        if made == .password { form.way = .password }
        // It came after the form had opened, and before it was sent.
        scene.server.answer(made.list, 200, made == .invite ? "[\(inviteText("i-old"))]" : "[\(meText),\(newUserText(password: nil))]")
        scene.server.fail(made.line, URLError(.networkConnectionLost))
        await form.save()
        sheets.sheet = nil
        #expect(form.saved == .taken)
        #expect(reports(sheets, scene) == [[
            made.mayExist, made.about,
            "The server did not confirm it, and the list has no new one so far. A slow server can still create it, so load the lists of users and invites again before you try once more.",
        ]])
    }

    /// One is in the list of invites, the other in the list of users. Each list settles its own.
    @Test func anInviteAndAUserLeaveTwoNotices() async throws {
        let scene = try await scene()
        let (form, sheets) = try await lostForm(scene, .invite)
        form.way = .password
        enterLee(form)
        scene.server.fail(createUser, URLError(.networkConnectionLost))
        await form.save()
        sheets.sheet = nil
        #expect(reports(sheets, scene).map { $0.prefix(2) } == [
            ["The invite may have been created", "This is about kim@new.example."], ["The user may have been created", "This is about lee@new.example."],
        ])
        scene.show(meText, Made.password.lee)
        await scene.users.load()
        #expect(reports(sheets, scene).map { $0[1].prefix(20) } == ["This is about kim@ne", "The server did not c"])
        kimArrives(scene, .invite)
        await sheets.invites.load()
        #expect(titles(sheets, scene) == ["The link did not arrive", "The user may have been created"])
    }

    @Test func closingWithoutAListSaysThatNobodyKnows() async throws {
        let scene = try await scene()
        let (form, sheets) = try await form(scene)
        scene.server.fail(createInvite, URLError(.networkConnectionLost))
        await form.save()
        scene.server.answer("GET /api/users/invites", 500)
        await form.save()
        sheets.sheet = nil
        #expect(form.saved == .unknown && reports(sheets, scene) == [[
            Made.invite.mayExist, Made.invite.about,
            "The server did not confirm it, and Carnelian could not find out whether it worked. Load the lists of users and invites again before you try once more.",
        ]])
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
        #expect(text(form.noticeTitle) == "The invite is not in the list so far" && form.quote?.contains("taken") == true)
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
        let (form, sheets) = try await form(scene)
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
        // Lee is still open.
        sheets.sheet = nil
        #expect(reports(sheets, scene).map { $0.prefix(2) } == [["The user may have been created", "This is about lee@new.example."]])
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
        #expect(titles(sheets, scene) == ["The invite may have been created"])
        #expect(sheets.noticeCount == 1)
        // Neither the users nor an invite list that is not whole say anything about it.
        await scene.users.load()
        #expect(!reports(sheets, scene).isEmpty)
        await sheets.invites.load()
        #expect(!reports(sheets, scene).isEmpty)
        scene.server.answer("GET /api/users/invites", 200, "[5]")
        // No longer fails, because nobody sends that.
        scene.server.fail("GET /api/users/invites", URLError(.notConnectedToInternet), after: "never")
        await sheets.invites.load()
        #expect(sheets.invites.list?.skipped == 1)
        #expect(reports(sheets, scene).first?.last?.contains("could not find out") == true)
        scene.server.answer("GET /api/users/invites", 200, "[]")
        await sheets.invites.load()
        #expect(reports(sheets, scene).first?.last?.contains("has no new one so far") == true)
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
        #expect(titles(sheets, scene) == ["The user may have been created"])
        await sheets.invites.load()
        await scene.users.load()
        #expect(!reports(sheets, scene).isEmpty)
        scene.show(meText)
        await scene.users.load()
        #expect(reports(sheets, scene).first?.last?.contains("has no new one so far") == true)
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
        #expect(form.noticeSentences.map(text) == ["The server did not confirm a new user. Somebody with this address was in the list before you tried. A slow server can still create it, so Carnelian checks the list first if you save again."])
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
            The server did not confirm the new user. Kim is in the list now and may be this new user, if nobody else created the user meanwhile.

            If the server made up a password, Carnelian did not get it and cannot fetch it later. Ask whoever else manages this network before you do anything with this user.

            This is about an earlier attempt. This time Carnelian looked at the list first and sent nothing for kim@new.example.
            """)
    }

    /// An invite and a user with the same address are two things.
    @Test(arguments: [true, false]) func theOtherWayForTheSameAddressIsAnotherAttempt(_ isRefused: Bool) async throws {
        let scene = try await scene()
        let (form, _) = try await lostForm(scene, .invite)
        form.way = .password
        if isRefused { scene.server.answer(createUser, 409, #"{"message":"no"}"#) }
        kimArrives(scene, .invite, onceSent: isRefused ? createUser : nil)
        await form.save()
        expectKim(form, .invite)
        #expect(scene.writes.count == (isRefused ? 2 : 1))
        #expect(text(try #require(form.outcome(in: scene.session)).text).contains(isRefused ? "The latest attempt, for kim@new.example, did not work." : "sent nothing for kim@new.example."))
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
        #expect(text(try #require(form.outcome(in: scene.session)).text).hasSuffix("Delete the user, then create the user again."))
        #expect(text(try #require(form.outcome(in: mayNot)).text).hasSuffix("Somebody who may delete users has to delete this user. After that you can create the user again."))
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
        #expect(titles(sheets, scene) == ["The invite may have been created"])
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

    /// "Sent nothing" is about the latest attempt, and the title is about the one before.
    @Test func anUnkeptDashboardAddressComesAfterTheAttemptBefore() async throws {
        let scene = try await scene()
        let (form, _) = try await lostForm(scene, .invite)
        scene.server.answer(createInvite, 422, #"{"message":"no"}"#)
        await form.save()
        scene.peers.app.keychain.fail { call, _ in call == .add || call == .update ? errSecInteractionNotAllowed : nil }
        form.dashboard.text = "dash.example.com"
        await form.save()
        #expect(scene.writes.count == 2)
        #expect(text(form.noticeTitle) == "The invite is not in the list so far")
        #expect(form.noticeSentences.map(text) == [
            "The server did not confirm it. A slow server can still create it, so Carnelian checks the list first if you save again.", Self.latestFailed,
            "This device could not keep the address of the dashboard, so Carnelian sent nothing. Try again.",
        ])
        // That was the answer to the attempt before this one.
        #expect(form.quote == nil)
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
        #expect(text(try #require(form.outcome(in: scene.session)).text) == "The server did not confirm the new user. Kim is in the list now and may be this new user, if nobody else created the user meanwhile.")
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
        #expect(form.noticeSentences.map(text) == ["The server did not confirm a new invite. One for this address was in the list before you tried. A slow server can still create it, so Carnelian checks the list first if you save again."])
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
        let sheets = UserSheets(users: scene.users, groups: scene.groups)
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
        let sheets = UserSheets(users: scene.users, groups: scene.groups)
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
        let sheets = UserSheets(users: scene.users, groups: scene.groups)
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
        let sheets = UserSheets(users: scene.users, groups: scene.groups)
        await sheets.startNew(isServiceUser: false, session)
        #expect(sheets.sheet == nil)
    }
}
