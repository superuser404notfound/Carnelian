import Foundation
import NetBirdKit
import Testing
@testable import Carnelian

private let own = StoredLogin(secret: "nbp_own", tokenID: "t-own", expiresAt: Date(timeIntervalSinceNow: 90 * 86400))
private let pasted = StoredLogin(secret: "nbp_own", tokenID: nil, expiresAt: nil)
private let everything = #""create":true,"read":true,"delete":true"#

nonisolated func tokenText(_ id: String, name: String, days: Double = 30, used: String? = nil) -> String {
    let expiry = Date(timeIntervalSinceNow: days * 86400).formatted(.iso8601)
    return #"{"id":"\#(id)","name":"\#(name)","expiration_date":"\#(expiry)"\#(used.map { #","last_used":"\#($0)""# } ?? "")}"#
}

/// Ada uses the app. Runner is a service user, Kim a person.
final class TokenScene {
    let peers: PeerScene
    let users: UserStore
    var server: FakeServer { peers.server }
    var session: ServerSession { get throws { try peers.session } }

    init(login: StoredLogin = own, pats: String = everything, role: String = "owner") async throws {
        peers = try await PeerScene(user: userWithAllRights.replacing(#""peers":{"#, with: #""pats":{\#(pats)},"peers":{"#))
        peers.app.credentials.put(login, for: peers.home.address)
        peers.model.lock()
        await peers.model.unlock()
        users = UserStore(session: try peers.session)
        server.answer("GET /api/users", 200, "[\(userText("user-one", name: "Ada", role: role, isCurrent: true)),\(userText()),\(userText("runner", name: "Runner", isService: true))]")
        await users.load()
    }

    func show(_ tokens: String..., of user: String = "runner", onceSent line: String? = nil) {
        let (list, body) = ("GET /api/users/\(user)/tokens", "[\(tokens.joined(separator: ","))]")
        if let line { server.answer(list, 200, body, onceSent: line) } else { server.answer(list, 200, body) }
    }

    func model(_ user: String = "runner") throws -> TokensModel { TokensModel(userID: user, users: users, session: try session) }

    func loaded(_ user: String = "runner") async throws -> TokensModel {
        let model = try model(user)
        await model.refresh()
        return model
    }

    /// The form, filled in.
    func form(_ user: String = "runner", name: String = "deploy") async throws -> TokensModel {
        let model = try model(user)
        await model.startNew(try session)
        #expect(model.isFormOpen)
        model.name = name
        return model
    }

    var posts: Int { server.lines.count { $0.hasPrefix("POST") } }
}

@Suite(.timeLimit(.minutes(1)))
struct TokensModelTests {
    private let create = "POST /api/users/runner/tokens"
    private let created = #"{"plain_token":"nbp_made-up","personal_access_token":{"id":"t-new","name":"deploy","expiration_date":"2027-03-29T08:00:00Z"}}"#

    private func delete(_ model: TokensModel, _ id: String, _ session: ServerSession) async throws {
        let token = try #require(model.list?.items.first { $0.id == id })
        let question = try #require(model.warning(for: token, session))
        await question.perform()
    }

    /// The form after a first attempt that the server did not confirm, and that is not in the list.
    private func lost(_ scene: TokenScene) async throws -> (TokensModel, ServerSession) {
        scene.show()
        scene.server.fail(create, URLError(.networkConnectionLost))
        let model = try await scene.form(), session = try scene.session
        await model.create(session)
        #expect(model.finding == .notThere)
        scene.server.stopFailing(create)
        return (model, session)
    }

    /// Below "The token may have been created", above the list.
    private func listNotice(_ model: TokensModel) -> String? { model.findingText.map(text) }

    // MARK: The list

    @Test func theNextToExpireComesFirst() async throws {
        let scene = try await TokenScene()
        scene.show(tokenText("c", name: "late", days: 300), #"{"id":"d","name":"never"}"#, tokenText("a", name: "old", days: -3), tokenText("b", name: "soon", days: 3))
        let tokens = try #require(await scene.loaded().visible)
        #expect(tokens.map(\.displayName) == ["old", "soon", "late", "never"])
        #expect(tokens.map { $0.isExpired() } == [true, false, false, false])
    }

    @Test func nullIsAnEmptyList() async throws {
        let scene = try await TokenScene()
        scene.server.answer("GET /api/users/runner/tokens", 200, "null")
        let model = try await scene.loaded()
        #expect(model.visible?.isEmpty == true)
        #expect(model.loadProblem == nil)
    }

    /// "Never used" only if the server says so, not for a time the app cannot read.
    @Test(arguments: [(nil, true), ("0001-01-01T00:00:00Z", true), ("yesterday", false), ("2026-12-29T08:19:42.81961384Z", false)] as [(String?, Bool)])
    func aTokenWithoutUseSaysSo(_ used: String?, _ isUnused: Bool) async throws {
        let scene = try await TokenScene()
        scene.show(tokenText("a", name: "a", used: used))
        let token = try #require(await scene.loaded().visible?.first)
        #expect(token.isUnused == isUnused)
        #expect((token.lastUsed != nil) == (used?.hasPrefix("2026") == true))
    }

    // MARK: Rights

    @Test func tokensOfOtherPeopleAreNotOffered() async throws {
        let scene = try await TokenScene()
        let session = try scene.session
        let token = try #require(AccessToken(raw: json(tokenText("x", name: "x"))))
        for (user, isOffered) in [("user-one", true), ("runner", true), ("u-kim", false)] {
            let entry = try #require(scene.users.list?.items.first { $0.id == user })
            #expect(UserRights(entry, me: scene.users.me, session: session).readsTokens == isOffered)
            let model = try scene.model(user)
            #expect(model.offersNew(session) == isOffered)
            #expect(model.offersDeleting(token, session) == isOffered)
        }
    }

    @Test func anAuditorCannotCreateTokens() async throws {
        let scene = try await TokenScene(pats: #""read":true"#, role: "auditor")
        scene.show(tokenText("a", name: "a"), of: "user-one")
        let model = try await scene.loaded("user-one"), session = try scene.session
        let token = try #require(model.visible?.first)
        #expect(!model.offersNew(session))
        #expect(!model.offersDeleting(token, session))
        #expect(model.warning(for: token, session) == nil)
        await model.startNew(session)
        #expect(!model.isFormOpen)
        model.name = "x"
        await model.create(session)
        #expect(scene.peers.writes.isEmpty)
    }

    /// Read-only mode can change while the page is open.
    @Test func theCurrentSessionCounts() async throws {
        let scene = try await TokenScene()
        scene.show(tokenText("a", name: "a"))
        let model = try await scene.loaded(), token = try #require(model.visible?.first)
        let before = try scene.session
        #expect(model.offersNew(before) && model.offersDeleting(token, before))
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        let after = try scene.session
        #expect(!model.offersNew(after) && !model.offersDeleting(token, after))
    }

    @Test func withoutTheRightNothingIsLoaded() async throws {
        let scene = try await TokenScene(pats: "")
        let model = try await scene.loaded("user-one")
        #expect(model.list == nil)
        #expect(!scene.server.lines.contains("GET /api/users/user-one/tokens"))
    }

    // MARK: The token of the app

    @Test func theOwnTokenCannotBeDeletedHere() async throws {
        let scene = try await TokenScene()
        scene.show(tokenText("t-own", name: "Carnelian"), tokenText("a", name: "script"), of: "user-one")
        let model = try await scene.loaded("user-one"), session = try scene.session
        let tokens = try #require(model.list?.items)
        #expect(tokens.map(model.isInUse) == [true, false])
        #expect(model.warning(for: tokens[0], session) == nil)
        #expect(!model.offersDeleting(tokens[0], session))
        // The app knows which one it uses, so there is nothing to warn about.
        let other = try #require(model.warning(for: tokens[1], session))
        #expect(other.selfLockout == nil)
    }

    @Test func aPastedTokenWarns() async throws {
        let scene = try await TokenScene(login: pasted)
        let used = "2026-12-29T08:00:00Z", before = "2026-12-01T08:00:00Z"
        scene.show(tokenText("a", name: "laptop", used: before), tokenText("b", name: "phone", used: used), tokenText("c", name: "spare"), of: "user-one")
        scene.show(tokenText("d", name: "deploy"))
        let model = try await scene.loaded("user-one"), session = try scene.session
        let tokens = try #require(model.list?.items)
        #expect(!tokens.contains(where: model.isInUse))
        for token in tokens {
            let words = text(try #require(model.warning(for: token, session)?.selfLockout))
            #expect(words.contains("does not know which one of these it is"))
            #expect(words.contains(token.id == "b" ? "It probably is this one. In this list, it was used last." : "The one used last in this list is “phone”."))
        }
        // It cannot be the one of a service user.
        let runners = try await scene.loaded(), deploy = try #require(runners.visible?.first)
        let question = try #require(runners.warning(for: deploy, session))
        #expect(question.selfLockout == nil)
    }

    @Test func deletingThePastedTokenSaysWhatHappened() async throws {
        let scene = try await TokenScene(login: pasted)
        let line = "DELETE /api/users/user-one/tokens/a"
        scene.show(tokenText("a", name: "phone"), of: "user-one")
        let model = try await scene.loaded("user-one")
        scene.server.answer(line)
        // The answer of 0.86.0, with the hash in it.
        scene.server.answer("GET /api/users/user-one/tokens", 404, #"{"message":"invalid token: token nbp_hash-of-it not found"}"#, onceSent: line)
        try await delete(model, "a", try scene.session)
        #expect(model.isShutOut)
        #expect(model.failure == nil)
        #expect(model.loadProblem == .unauthorized)
        #expect(model.noticeCount == 1)
        #expect(!String(describing: model.loadProblem).contains("hash"))
        // The login goes nowhere by itself.
        #expect(scene.peers.app.credentials.login(for: scene.peers.home.address) == pasted)
    }

    /// The first reload fails for another reason, and only the next one brings the 404.
    @Test func aLateRefusalIsStillExplained() async throws {
        let scene = try await TokenScene(login: pasted)
        let line = "DELETE /api/users/user-one/tokens/a", list = "GET /api/users/user-one/tokens"
        scene.show(tokenText("a", name: "phone"), of: "user-one")
        let model = try await scene.loaded("user-one")
        scene.server.answer(line)
        scene.server.answer(list, 503, onceSent: line)
        try await delete(model, "a", try scene.session)
        #expect(!model.isShutOut)
        scene.server.answer(list, 404, #"{"message":"invalid token: token nbp_hash-of-it not found"}"#)
        await model.refresh()
        #expect(model.isShutOut)
        #expect(model.noticeCount == 1)
        await model.refresh()
        #expect(model.noticeCount == 1)
        // A mistake of the server, the login works after all.
        scene.show(of: "user-one")
        await model.refresh()
        #expect(!model.isShutOut)
    }

    /// The login has worked since, so a later refusal has another reason.
    @Test func aListThatLoadsEndsTheSuspicion() async throws {
        let scene = try await TokenScene(login: pasted)
        let line = "DELETE /api/users/user-one/tokens/a", list = "GET /api/users/user-one/tokens"
        scene.show(tokenText("a", name: "phone"), of: "user-one")
        let model = try await scene.loaded("user-one")
        scene.server.answer(line)
        scene.server.answer(list, 200, "[]", onceSent: line)
        try await delete(model, "a", try scene.session)
        scene.server.answer(list, 401)
        await model.refresh()
        #expect(!model.isShutOut)
        #expect(model.loadProblem == .unauthorized)
    }

    // MARK: Creating

    @Test func theDaysAreLimited() async throws {
        let scene = try await TokenScene()
        scene.show()
        let model = try await scene.form(), session = try scene.session
        #expect(model.days == 90)
        for (days, isRight) in [(nil, false), (0, false), (1, true), (365, true), (366, false), (-1, false)] as [(Int?, Bool)] {
            model.days = days
            #expect(model.canCreate == isRight, "\(String(describing: days))")
            if !isRight { await model.create(session) }
        }
        #expect(scene.posts == 0)
        (model.days, model.name) = (90, "  ")
        #expect(!model.canCreate)
    }

    @Test func aNewTokenIsShownOnce() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.answer(create, 200, created)
        let model = try await scene.form(name: " deploy "), session = try scene.session
        model.days = 30
        await model.create(session)
        let sent = try #require(scene.server.sent.last { $0.line == create })
        #expect(try json(sent.body) == json(#"{"name":"deploy","expires_in":30}"#))
        let secret = try #require(model.secret)
        #expect(secret.text == "nbp_made-up")
        #expect(secret.kind == .accessToken(user: "Runner", expiresAt: Date(timeIntervalSince1970: 1_806_307_200)))
        #expect(!model.canCreate)
        // A lock empties it, however long somebody holds it.
        scene.peers.model.lock()
        #expect(secret.text == nil)
        model.forgetSecret()
        #expect(model.secret == nil)
    }

    @Test func aTokenThatComesAfterTheLockIsNotKept() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.answer(create, 200, created)
        let gate = Gate()
        gate.close()
        scene.server.hold(create, at: gate)
        let model = try await scene.form(), session = try scene.session
        let creation = Task { await model.create(session) }
        await gate.waitForArrival()
        scene.peers.model.lock()
        gate.open()
        await creation.value
        #expect(model.secret?.text == nil)
        #expect(scene.peers.app.changes.note == ConfirmedChanges.Note(change: .newToken, isDone: true))
    }

    /// 200 without a token is the same: there may be one, and it is nowhere.
    @Test(arguments: ["lost", "500", "empty"]) func aLostAnswerNamesTheTokenToDelete(_ kind: String) async throws {
        let scene = try await TokenScene()
        // One with the same name was there before.
        let old = tokenText("t-old", name: "deploy")
        scene.show(old)
        switch kind {
        case "lost": scene.server.fail(create, URLError(.networkConnectionLost))
        case "500": scene.server.answer(create, 500)
        default: scene.server.answer(create, 200, #"{"personal_access_token":{"id":"t-new","name":"deploy"}}"#)
        }
        let model = try await scene.form(), session = try scene.session
        scene.show(old, tokenText("t-new", name: "deploy"), tokenText("t-else", name: "other"), onceSent: create)
        await model.create(session)
        #expect(model.lostTokens.map(\.id) == ["t-new"])
        #expect(model.finding == nil)
        #expect(!model.isFormOpen)
        #expect(model.noticeCount == 1)
        #expect(model.secret == nil)
        #expect(scene.posts == 1)

        // The advice is done with once the token is gone.
        scene.server.answer("DELETE /api/users/runner/tokens/t-new")
        try await delete(model, "t-new", session)
        #expect(model.lostTokens.isEmpty)
    }

    @Test func aTokenThatWasNotMadeCanBeTriedAgain() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.fail(create, URLError(.networkConnectionLost))
        let model = try await scene.form(), session = try scene.session
        await model.create(session)
        #expect(model.finding == .notThere)
        #expect(model.isFormOpen && model.canCreate)
        #expect(scene.posts == 1)
    }

    /// The server was only slow. The first token comes into the list after the app has said that it is not there.
    @Test func aTokenThatComesLateIsStillNamed() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.fail(create, URLError(.networkConnectionLost))
        let model = try await scene.form(), session = try scene.session
        await model.create(session)
        #expect(model.finding == .notThere)
        model.isFormOpen = false
        let count = model.noticeCount
        scene.show(tokenText("t-late", name: "deploy"), tokenText("t-else", name: "other"))
        await model.refresh()
        #expect(model.lostTokens.map(\.id) == ["t-late"])
        #expect(model.finding == nil)
        #expect(model.noticeCount == count + 1)
        // Said once, and not again after the next list.
        await model.refresh()
        #expect(model.noticeCount == count + 1)
    }

    /// One with the same name can also come from the dashboard, and the app cannot tell them apart.
    @Test func aLostTokenIsOnlyProbablyTheOne() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.fail(create, URLError(.networkConnectionLost))
        let model = try await scene.form(), session = try scene.session
        await model.create(session)
        scene.show(tokenText("t-late", name: "deploy"))
        await model.refresh()
        #expect(model.lostSentences(in: session).map(text) == [
            "The access token “deploy” is in the list now. It may be the new one that did not arrive. In that case nobody has seen it, and it cannot be shown any more.",
            "If it was not made elsewhere, delete it. After that you can create a new one.",
        ])
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        #expect(text(try #require(model.lostSentences(in: try scene.session).last)) == "If it was not made elsewhere, somebody who may delete access tokens should delete it.")
    }

    /// Nobody can delete the token of somebody else, not even the owner of the network.
    @Test func onlyYouCanDeleteYourOwnToken() async throws {
        let scene = try await TokenScene(), line = "POST /api/users/user-one/tokens"
        scene.show(of: "user-one")
        scene.server.fail(line, URLError(.networkConnectionLost))
        let model = try await scene.form("user-one"), session = try scene.session
        scene.show(tokenText("t-new", name: "deploy"), of: "user-one", onceSent: line)
        await model.create(session)
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        #expect(text(try #require(model.lostSentences(in: try scene.session).last))
            == "If it was not made elsewhere, it should be deleted. Only you can do that, with read-only mode off and a role that allows it.")
    }

    /// The list from before says nothing about now.
    @Test func withoutALookThereIsNoSecondTry() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.fail(create, URLError(.networkConnectionLost))
        let model = try await scene.form(), session = try scene.session
        await model.create(session)
        #expect(model.finding == .notThere)
        scene.server.answer("GET /api/users/runner/tokens", 500)
        await model.create(session)
        #expect(scene.posts == 1)
        #expect(model.finding == .unknown)
        #expect(model.isFormOpen)
        #expect(model.attemptCount == 2)
    }

    /// Right before a second one is made, it stops at the first.
    @Test func aTokenThatComesLateStopsTheSecondTry() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.fail(create, URLError(.networkConnectionLost))
        let model = try await scene.form(), session = try scene.session
        await model.create(session)
        #expect(model.finding == .notThere)
        scene.show(tokenText("t-late", name: "deploy"))
        await model.create(session)
        #expect(scene.posts == 1)
        #expect(!model.isFormOpen)
        #expect(model.lostTokens.map(\.id) == ["t-late"])
    }

    /// The clear no is only about the second one, also in a form that opened after the loss.
    @Test(arguments: [true, false]) func aRefusalDoesNotSettleTheAttemptBefore(_ isNewForm: Bool) async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.fail(create, URLError(.networkConnectionLost))
        let model = try await scene.form(), session = try scene.session
        await model.create(session)
        #expect(model.formNotice.map { text($0.title) } == "The token is not in the list so far")
        if isNewForm {
            model.isFormOpen = false
            await model.startNew(session)
            #expect(model.isFormOpen && model.formNotice == nil)
            model.name = "deploy"
        }
        scene.server.stopFailing(create)
        scene.server.answer(create, 422, #"{"message":"no"}"#)
        await model.create(session)
        #expect(scene.posts == 2 && model.isFormOpen)
        let notice = try #require(model.formNotice)
        #expect(text(notice.title) == "The token is not in the list so far" && notice.quote == "“no”")
        #expect(notice.sentences.map(text) == [
            "It did not arrive here. A slow server can still create it, so Carnelian looks at the list first if you save again.", "The latest attempt did not work.",
            text(APIError.rejected(message: "no").reasonForInvites.text),
        ])
        scene.show(tokenText("t-late", name: "deploy"))
        await model.create(session)
        #expect(scene.posts == 2 && !model.isFormOpen && model.lostTokens.map(\.id) == ["t-late"])
    }

    /// The refusal can be about the second one while the first one arrives.
    @Test func anArrivalDuringTheRefusalIsFound() async throws {
        let scene = try await TokenScene()
        let (model, session) = try await lost(scene)
        scene.server.answer(create, 422, #"{"message":"no"}"#)
        scene.show(tokenText("t-late", name: "deploy"), onceSent: create)
        await model.create(session)
        #expect(scene.posts == 2 && !model.isFormOpen && model.lostTokens.map(\.id) == ["t-late"])
        // The form is gone, so the list has the reason.
        #expect(model.lostSentences(in: session).map(text).suffix(3) == ["The latest attempt did not work.", text(APIError.rejected(message: "no").reasonForInvites.text), "“no”"])
        await model.startNew(session)
        #expect(model.lostSentences(in: session).count == 2)
    }

    @Test func aRefusalWithoutAListAfterwardsLeavesItOpen() async throws {
        let scene = try await TokenScene()
        let (model, session) = try await lost(scene)
        scene.server.answer(create, 422, #"{"message":"no"}"#)
        scene.server.answer("GET /api/users/runner/tokens", 500, onceSent: create)
        await model.create(session)
        let notice = try #require(model.formNotice)
        #expect(model.isFormOpen && text(notice.title) == "The token may have been created" && notice.quote == "“no”")
        #expect(notice.sentences.map(text).suffix(2) == ["The latest attempt did not work.", text(APIError.rejected(message: "no").reasonForInvites.text)])
    }

    /// The new entry that cannot be read may be the lost one.
    @Test func anUnreadableEntryStopsTheSecondTry() async throws {
        let scene = try await TokenScene()
        let (model, session) = try await lost(scene)
        scene.show("5")
        await model.create(session)
        #expect(scene.posts == 1 && model.isFormOpen && model.finding == .unknown)
        #expect(model.formNotice.map { text($0.title) } == "The token may have been created")
        // One that went again was not it.
        scene.show()
        await model.create(session)
        #expect(scene.posts == 2)
    }

    /// Whoever closes the form still hears about it, also after a later one that worked.
    @Test(arguments: [true, false]) func closingAfterALossLeavesTheNotice(_ hasList: Bool) async throws {
        let scene = try await TokenScene()
        let (model, session) = try await lost(scene)
        if !hasList {
            scene.server.answer("GET /api/users/runner/tokens", 500)
            await model.create(session)
        }
        let count = model.noticeCount
        model.isFormOpen = false
        #expect(model.noticeCount == count + 1)
        #expect(listNotice(model)?.hasPrefix(hasList ? "The server did not confirm it, and it is not in the list so far." : "It did not arrive here, and Carnelian could not find out") == true)
        // The page loads the list then, and that says nothing new.
        await model.refresh()
        #expect(model.noticeCount == count + 1 && (listNotice(model) != nil) == true)
        scene.show()
        await model.startNew(session)
        #expect(model.isFormOpen && model.formNotice == nil)
        model.name = "other"
        scene.server.answer(create, 200, created)
        await model.create(session)
        model.secret?.close()
        model.isFormOpen = false
        model.forgetSecret()
        await model.refresh()
        #expect(listNotice(model) != nil)
        scene.show(tokenText("t-late", name: "deploy"))
        await model.refresh()
        #expect(listNotice(model) == nil && model.lostTokens.map(\.id) == ["t-late"])
    }

    /// The one that did arrive has the same name and is not lost. The one before can still come.
    @Test func theTokenOfTheSecondTryIsNotTheLostOne() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.fail(create, URLError(.networkConnectionLost), after: create)
        let model = try await scene.form(), session = try scene.session
        await model.create(session)
        #expect(model.finding == .notThere)
        scene.server.stopFailing(create)
        scene.server.answer(create, 200, created)
        await model.create(session)
        #expect(model.secret?.text == "nbp_made-up")
        scene.show(tokenText("t-new", name: "deploy"))
        await model.refresh()
        #expect(model.lostTokens.isEmpty)
        scene.show(tokenText("t-new", name: "deploy"), tokenText("t-late", name: "deploy"))
        await model.refresh()
        #expect(model.lostTokens.map(\.id) == ["t-late"])
    }

    /// A list can have the new token before its own answer comes, and until then it would look like the lost one.
    @Test(arguments: [true, false], [true, false]) func aRequestThatIsOutIsNotTakenForTheLostOne(_ works: Bool, _ hasArrived: Bool) async throws {
        let scene = try await TokenScene()
        let (model, session) = try await lost(scene)
        scene.server.answer(create, works ? 200 : 422, works ? created : #"{"message":"no"}"#)
        let gate = Gate()
        gate.close()
        scene.server.hold(create, at: gate)
        let creation = Task { await model.create(session) }
        await gate.waitForArrival()
        let tokens = (works ? ["t-new"] : []) + (hasArrived ? ["t-late"] : [])
        scene.server.answer("GET /api/users/runner/tokens", 200, "[\(tokens.map { tokenText($0, name: "deploy") }.joined(separator: ","))]")
        await model.refresh()
        #expect(model.lostIDs.isEmpty && model.finding == nil)
        gate.open()
        await creation.value
        #expect((model.secret != nil) == works)
        #expect(model.lostTokens.map(\.id) == (hasArrived ? ["t-late"] : []))
        #expect(model.finding == (hasArrived ? nil : .notThere))
        guard !hasArrived else { return }
        // The first one can still come.
        scene.server.answer("GET /api/users/runner/tokens", 200, "[\((tokens + ["t-late"]).map { tokenText($0, name: "deploy") }.joined(separator: ","))]")
        await model.refresh()
        #expect(model.lostTokens.map(\.id) == ["t-late"])
    }

    /// The list on screen got the lost one while the second request was out, and no list comes after the answer. What that list
    /// has counts. What it does not have says nothing.
    @Test(arguments: [422, 500], [true, false]) func whatCameDuringARequestCountsWithoutALaterList(_ status: Int, _ hasArrived: Bool) async throws {
        let scene = try await TokenScene()
        let (model, session) = try await lost(scene)
        scene.server.answer(create, status, #"{"message":"no"}"#)
        let gate = Gate()
        gate.close()
        scene.server.hold(create, at: gate)
        let creation = Task { await model.create(session) }
        await gate.waitForArrival()
        if hasArrived { scene.show(tokenText("t-late", name: "deploy")) }
        await model.refresh()
        scene.server.answer("GET /api/users/runner/tokens", 500)
        gate.open()
        await creation.value
        #expect(scene.posts == 2)
        #expect(model.lostTokens.map(\.id) == (hasArrived ? ["t-late"] : []))
        #expect(model.isFormOpen != hasArrived)
        // After a 500 there are two lost ones, and only one of them has turned up.
        #expect(model.finding == (hasArrived && status == 422 ? nil : .unknown))
    }

    /// Two answers lost: what comes first is one of them, and the other can still come.
    @Test func twoLostTokensAreBothNamed() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.fail(create, URLError(.networkConnectionLost))
        let model = try await scene.form(), session = try scene.session
        await model.create(session)
        await model.create(session)
        #expect(scene.posts == 2)
        #expect(model.finding == .notThere)
        for ids in [["t-1"], ["t-1", "t-2"]] {
            scene.server.answer("GET /api/users/runner/tokens", 200, "[\(ids.map { tokenText($0, name: "deploy") }.joined(separator: ","))]")
            await model.refresh()
            #expect(model.lostIDs == Set(ids))
        }
    }

    /// Without the list nobody knows, and a second try looks there first.
    @Test func anUnknownResultIsNeverRepeatedBlindly() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.fail(create, URLError(.networkConnectionLost))
        let list = "GET /api/users/runner/tokens"
        let model = try await scene.form(), session = try scene.session
        scene.server.answer(list, 500, "{}", onceSent: create)
        await model.create(session)
        #expect(model.finding == .unknown)
        #expect(model.isFormOpen)
        await model.create(session)
        #expect(model.finding == .unknown)
        #expect(scene.posts == 1)
        #expect(model.attemptCount == 2)

        scene.show(tokenText("t-new", name: "deploy"))
        await model.create(session)
        #expect(model.lostTokens.map(\.id) == ["t-new"])
        #expect(!model.isFormOpen)
        #expect(scene.posts == 1)
    }

    @Test func aFormThatOpensAfterALossShowsTheTokenFirst() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.fail(create, URLError(.networkConnectionLost))
        let model = try await scene.form(), session = try scene.session
        scene.server.answer("GET /api/users/runner/tokens", 500, "{}", onceSent: create)
        await model.create(session)
        model.isFormOpen = false
        scene.show(tokenText("t-new", name: "deploy"))
        await model.startNew(session)
        #expect(!model.isFormOpen)
        #expect(model.lostTokens.map(\.id) == ["t-new"])
    }

    /// iOS took the page of a token away, and it comes back while the next form gets ready.
    @Test func aNewFormDoesNotReplaceATokenThatCameBack() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.answer(create, 200, created)
        let model = try await scene.form(), session = try scene.session
        await model.create(session)
        model.isFormOpen = false
        let gate = Gate()
        gate.close()
        scene.server.hold("GET /api/users/runner/tokens", at: gate)
        let start = Task { await model.startNew(session) }
        await gate.waitForArrival()
        #expect(model.comesBack())
        gate.open()
        await start.value
        #expect(model.isFormOpen)
        #expect(model.secret?.text == "nbp_made-up")
        model.secret?.close()
    }

    /// The page of a token is on its way off the screen, and nobody knows yet that it has to come back.
    @Test func startNewWaitsForATokenThatComesBack() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.answer(create, 200, created)
        let model = try await scene.form(), session = try scene.session
        await model.create(session)
        model.isFormOpen = false
        await model.startNew(session)
        #expect(!model.isFormOpen)
        #expect(model.comesBack())
        #expect(model.secret?.text == "nbp_made-up")
        model.secret?.close()
        model.isFormOpen = false
        model.forgetSecret()
        await model.startNew(session)
        #expect(model.isFormOpen)
    }

    /// It may be the entry that could not be read.
    @Test func aListWithABrokenEntryDoesNotSayThatTheTokenIsGone() async throws {
        let scene = try await TokenScene()
        let line = "DELETE /api/users/runner/tokens/a"
        scene.show(tokenText("a", name: "deploy"))
        let model = try await scene.loaded()
        scene.server.fail(line, URLError(.networkConnectionLost))
        scene.show("5", onceSent: line)
        try await delete(model, "a", try scene.session)
        let failure = try #require(model.failure)
        #expect(failure.isListed == nil)
        #expect(text(failure.title) == "The token may not have been deleted")
        #expect(text(failure.text) == "Carnelian could not check the whole list, so the token may still be there.")
    }

    @Test func withoutTheListThereIsNoForm() async throws {
        let scene = try await TokenScene()
        scene.server.answer("GET /api/users/runner/tokens", 500)
        let model = try scene.model()
        await model.startNew(try scene.session)
        #expect(!model.isFormOpen)
        #expect(model.noticeCount == 1)
    }

    @Test func aRefusedTokenHasTheReason() async throws {
        let scene = try await TokenScene()
        scene.show()
        scene.server.answer(create, 422, #"{"message":"no more tokens"}"#)
        let model = try await scene.form()
        await model.create(try scene.session)
        #expect(model.problem == .rejected(message: "no more tokens"))
        #expect(model.isFormOpen && model.attemptCount == 1)
    }

    // MARK: Deleting

    @Test func aDeletedTokenGoesFromTheList() async throws {
        let scene = try await TokenScene()
        scene.show(tokenText("a", name: "a"), tokenText("b", name: "b"))
        scene.server.answer("DELETE /api/users/runner/tokens/a")
        let model = try await scene.loaded(), session = try scene.session
        let first = try #require(model.visible?.first)
        let question = try #require(model.warning(for: first, session))
        #expect(text(question.consequence) == "Everything that uses this access token stops working at once.")
        #expect(scene.peers.writes.isEmpty)
        await question.perform()
        // The list still has it, that answer is older than the deletion for all we know.
        #expect(scene.peers.writes == ["DELETE /api/users/runner/tokens/a"])
        #expect(model.failure == nil)
        #expect(model.noticeCount == 0)
    }

    @Test func aFailedDeletionSaysWhatTheListHas() async throws {
        let scene = try await TokenScene()
        let line = "DELETE /api/users/runner/tokens/a"
        scene.show(tokenText("a", name: "a"))
        scene.server.answer(line, 500)
        let model = try await scene.loaded(), session = try scene.session
        try await delete(model, "a", session)
        #expect(model.failure?.isListed == true)
        #expect(model.failure.map { text($0.title) } == "The token may not have been deleted")
        scene.show(onceSent: line)
        try await delete(model, "a", session)
        #expect(model.failure?.isListed == false)
        #expect(model.failure.map { text($0.title) } == "The token is gone")
        #expect(model.noticeCount == 2)
        // A newer list knows better, one that does not come changes nothing.
        scene.server.answer("GET /api/users/runner/tokens", 500)
        await model.refresh()
        #expect(model.failure != nil)
        scene.show()
        await model.refresh()
        #expect(model.failure == nil)
    }

    // MARK: Words

    @Test func aTokenSaysWhatItCanDo() async throws {
        let scene = try await TokenScene()
        let session = try scene.session
        let (mine, runners) = (ShownSecret.Kind.accessToken(user: nil, expiresAt: nil), ShownSecret.Kind.accessToken(user: "Runner", expiresAt: .now))
        #expect(text(mine.purpose[0]) == "Whoever has this token can do everything in NetBird that you can do.")
        #expect(text(runners.purpose[0]) == "Whoever has this token can do everything in NetBird that Runner can do.")
        #expect(mine.purpose.count == 1 && runners.purpose.count == 2)
        #expect(text(mine.wayBack(in: session)) == "If it gets lost, delete the token in the list and create a new one.")
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        let readOnly = try scene.session
        #expect(text(mine.wayBack(in: readOnly)) == "If it gets lost, you need a new one. Only you can delete the lost one, with read-only mode off and a role that allows it.")
        #expect(text(runners.wayBack(in: readOnly)) == "If it gets lost, you need a new one. Somebody who may delete access tokens should delete the lost one.")
    }
}

/// Where the texts about a token that is left behind send people.
@Suite(.timeLimit(.minutes(1)))
struct TokenPlaceTests {
    private func place(_ scene: TokenScene, pin: String? = nil, of owner: TokenPlace.Owner = .sessionUser) throws -> String {
        let pins = CertificatePins(keychain: scene.peers.app.keychain)
        if let pin { try pins.confirm(pin, for: scene.peers.home.address) }
        return text(TokenPlace(at: scene.peers.home.address, of: owner, app: scene.peers.model, pins: pins).text)
    }

    private let here = "As long as you are signed in here, you find your access tokens in Carnelian under Users, on your own page."
    private let browser = "You can delete access tokens in the NetBird dashboard."
    private let elsewhere = "Use a device that already trusts the server’s certificate. The browser on this device would only warn you."

    @Test func theAppComesFirst() async throws {
        let scene = try await TokenScene()
        #expect(try place(scene) == here)
        #expect(try place(scene, of: .user("user-one")) == here)
        // Read-only is a choice of this app, the server would still take it.
        try scene.peers.model.setReadOnly(true, for: scene.peers.home)
        #expect(try place(scene) == browser)
        scene.peers.model.lock()
        #expect(try place(scene) == browser)
    }

    /// The dashboard would refuse them too, and so would the server anybody else who tried it for them.
    @Test func whoMayNotDeleteTokensIsNotSentToTheDashboard() async throws {
        let auditor = try await TokenScene(pats: #""read":true"#)
        let words = "Your role in this network does not let you delete access tokens. Somebody who manages its users can give you another role."
        #expect(try place(auditor) == words)
        try auditor.peers.model.setReadOnly(true, for: auditor.peers.home)
        #expect(try place(auditor) == words)
        #expect(try place(auditor, of: .unknown) == "The user it belongs to can delete it in the NetBird dashboard, if the role of that user allows it.")
    }

    @Test func theTokenOfAnotherUserIsNotHere() async throws {
        let scene = try await TokenScene()
        let words = "It belongs to another user than the one Carnelian is signed in with. That user can delete it in the NetBird dashboard."
        #expect(try place(scene, of: .user("user-two")) == words)
        #expect(try place(scene, pin: String(repeating: "ab", count: 32), of: .user("user-two")) == words + "\n\n" + elsewhere)
        #expect(try place(scene, of: .unknown).hasSuffix("Otherwise the user it belongs to can delete it in the NetBird dashboard, if the role of that user allows it.\n\n" + elsewhere))
    }

    @Test func anotherServerIsNotTheOpenOne() async throws {
        let scene = try await TokenScene()
        let pins = CertificatePins(keychain: scene.peers.app.keychain)
        let other = try ServerAddress(parsing: "other.local")
        #expect(text(TokenPlace(at: other, of: .sessionUser, app: scene.peers.model, pins: pins).text) == browser)
    }

    /// The browser of this device would warn there.
    @Test func aConfirmedCertificateNeedsAnotherDevice() async throws {
        let scene = try await TokenScene()
        #expect(try place(scene, pin: String(repeating: "ab", count: 32)) == here)
        scene.peers.model.lock()
        #expect(try place(scene) == browser + "\n\n" + elsewhere)
    }

    @Test func theProblemsOnTheWayToAServerNameThePlace() {
        for problem: ConnectModel.Problem in [
            .token(.mayExist(name: "x")), .token(.tooLate(name: "x")), .token(.leftBehind(name: "x")), .notSaved(leftover: "x"), .serverGone(leftover: "x"),
        ] {
            for place in [TokenPlace.app, .missingRight, .browser(.you, isElsewhere: false), .browser(.other, isElsewhere: true)] {
                let words = ConnectProblemText(problem, place: place).advice.map(text) ?? ""
                #expect(words.hasSuffix(text(place.text)), "\(words)")
            }
        }
    }
}
