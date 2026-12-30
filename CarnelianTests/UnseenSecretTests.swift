import NetBirdKit
import SwiftUI
import Testing
@testable import Carnelian

/// A sheet that iOS takes away by itself, with a secret nobody has yet.
@Suite(.timeLimit(.minutes(1)))
struct UnseenSecretTests {
    private let createInvite = "POST /api/users/invites", createUser = "POST /api/users", createToken = "POST /api/users/runner/tokens"
    private let created = #"{"plain_token":"nbp_made-up","personal_access_token":{"id":"t-new","name":"deploy","expiration_date":"2099-03-29T08:00:00Z"}}"#

    /// The form for a new user, with the link on it.
    private func link() async throws -> (UserScene, UserSheets, ShownSecret) {
        let scene = try await UserScene()
        scene.server.answer("GET /api/accounts", 200, #"[{"id":"a","settings":{"embedded_idp_enabled":true,"local_auth_disabled":false}}]"#)
        scene.server.answer("GET /api/users/invites", 200, "[]")
        scene.server.answer(createInvite, 200, inviteText(token: "nbi_made-up"))
        scene.server.answer("GET /api/users/invites", 200, "[\(inviteText())]", onceSent: createInvite)
        let sheets = UserSheets(users: scene.users, groups: scene.groups, session: scene.session)
        await sheets.startNew(isServiceUser: false, scene.session)
        guard case .new(let form)? = sheets.sheet else { throw APIError.unexpectedResponse }
        (form.name, form.email) = ("Kim", "kim@new.example")
        await form.save()
        return (scene, sheets, try #require(sheets.sheet?.secret))
    }

    private func token() async throws -> (TokenScene, TokensModel) {
        let scene = try await TokenScene()
        scene.show()
        scene.server.answer(createToken, 200, created)
        let model = try await scene.form()
        await model.create(try scene.session)
        #expect(model.isFormOpen)
        return (scene, model)
    }

    // MARK: What the secret says

    @Test func aPendingSecretIsOneNobodyHas() {
        let make = { ShownSecret(Secret("made-up"), kind: .password(email: "kim@new.example")) }
        let closed = make(), copied = make(), shared = make(), locked = make()
        #expect(closed.isPending)
        closed.close()
        copied.copy(to: FakePasteboard())
        shared.shared(isCompleted: true)
        locked.appDidLock()
        for secret in [closed, copied, shared, locked] {
            #expect(!secret.isPending)
            #expect(!secret.comesBack())
        }
    }

    @Test func aPageThatNeverStaysIsNotOpenedForever() {
        let secret = ShownSecret(Secret("made-up"), kind: .password(email: "kim@new.example"))
        var returns = 0
        while secret.comesBack(), returns < 100 {
            returns += 1
            // The list below it went too.
            #expect(secret.comesBack())
            secret.pageAppeared()
        }
        #expect(returns == 5)
    }

    /// Without its page it does not stay in memory.
    @Test func aSecretWaitsForItsPageOnlyForAMoment() async throws {
        let secret = ShownSecret(Secret("made-up"), kind: .password(email: "kim@new.example"), patience: .milliseconds(50))
        var losses = 0
        secret.onLoss = { _ in losses += 1 }
        #expect(secret.comesBack())
        secret.pageAppeared()
        try await Task.sleep(for: .milliseconds(200))
        #expect(secret.text == "made-up")
        #expect(secret.comesBack())
        await wait { secret.text == nil }
        #expect(losses == 1)
        #expect(text(secret.goneText) == "This page was closed for too long, so this is gone.")
        // The lock comes first here, and the page is only late.
        let locked = ShownSecret(Secret("made-up"), kind: .password(email: "kim@new.example"), patience: .milliseconds(50))
        locked.appDidLock()
        locked.forgetUnlessBack()
        try await Task.sleep(for: .milliseconds(200))
        #expect(text(locked.goneText) == "Carnelian was locked, so this is gone.")
    }

    // MARK: Links and passwords

    @Test func aLinkThatWentComesBack() async throws {
        let (scene, sheets, secret) = try await link()
        let sheet = try #require(sheets.sheet)
        sheets.sheet = nil
        sheets.sheetGone()
        #expect(sheets.sheet?.id == sheet.id)
        #expect(sheets.sheet?.secret === secret)
        #expect(secret.text?.hasSuffix("nbi_made-up") == true)
        #expect(sheets.unseen(scene.session).isEmpty)
        // Now the user closes it.
        secret.close()
        sheets.sheet = nil
        sheets.sheetGone()
        #expect(sheets.sheet == nil)
        #expect(sheets.unseen(scene.session).isEmpty)
    }

    @Test func aRenewedLinkComesBackToo() async throws {
        let (scene, sheets, secret) = try await link()
        secret.close()
        sheets.sheet = nil
        scene.server.answer("POST /api/users/invites/i-kim/regenerate", 200, #"{"invite_token":"nbi_new","invite_expires_at":"2099-01-02T03:04:05Z"}"#)
        sheets.openInvites(scene.session)
        guard case .invites(let model)? = sheets.sheet else { throw APIError.unexpectedResponse }
        await model.refresh()
        await (try #require(model.visible?.first.flatMap { model.warning(for: .renew, $0) })).perform()
        sheets.sheet = nil
        sheets.sheetGone()
        #expect(sheets.sheet?.secret?.text?.hasSuffix("nbi_new") == true)
    }

    /// The list was made anew, and with it everything that held the page.
    @Test func aLinkThatCannotComeBackIsNamed() async throws {
        let scene: UserScene
        do {
            let (made, sheets, _) = try await link()
            scene = made
            sheets.sheet = nil
        }
        let session = scene.session
        await wait { !session.reads.unseen.isEmpty }
        let sheets = UserSheets(users: scene.users, groups: scene.groups, session: session)
        let entry = try #require(sheets.unseen(session).first)
        #expect(entry == UnseenSecret(id: "i-kim", name: "kim@new.example", kind: entry.kind))
        #expect(!String(describing: entry).contains("nbi_"))
        #expect(entry.sentences(in: session).map(text) == [
            "It showed the invite link for kim@new.example.",
            "You have neither copied nor shared it, and Carnelian cannot show it again.\n\nIf you need a link later, renew the invite.",
        ])
        // Somebody has deleted it or used it.
        scene.server.answer("GET /api/users/invites", 200, "[]")
        await sheets.invites.load()
        #expect(sheets.unseen(session).isEmpty)
    }

    @Test func aNewSecretForTheSameEntryEndsTheNotice() async throws {
        let scene = try await UserScene(), reads = scene.session.reads
        let kind = ShownSecret.Kind.password(email: "kim@new.example"), entry = UnseenSecret(id: "u-new", name: "kim@new.example", kind: kind)
        do { reads.watch(ShownSecret(Secret("made-up"), kind: kind), as: entry) }
        #expect(reads.unseen == [entry])
        let next = ShownSecret(Secret("made-up"), kind: kind)
        reads.watch(next, as: entry)
        #expect(reads.unseen.isEmpty)
        next.close()
    }

    // MARK: Tokens

    @Test func aTokenThatWentComesBack() async throws {
        let (scene, model) = try await token()
        model.isFormOpen = false
        #expect(model.comesBack())
        #expect(model.isFormOpen)
        #expect(model.secret?.text == "nbp_made-up")
        model.secret?.close()
        model.isFormOpen = false
        #expect(!model.comesBack())
        model.forgetSecret()
        let reads = try scene.session.reads
        #expect(reads.unseen.isEmpty)
    }

    @Test func aTokenThatCannotComeBackIsNamedUntilItIsDeleted() async throws {
        let scene: TokenScene
        do { scene = try await token().0 }
        let session = try scene.session
        await wait { !session.reads.unseen.isEmpty }
        scene.server.answer("GET /api/users/runner/tokens", 200, "[\(tokenText("t-new", name: "deploy"))]")
        let model = TokensModel(userID: "runner", users: scene.users, session: session)
        await model.refresh()
        #expect(model.unseen.map(\.id) == ["t-new"])
        #expect(try text(#require(model.unseen.first?.sentences(in: session).first)) == "It showed the access token “deploy”.")
        // The page of another user has nothing to say about it.
        #expect(TokensModel(userID: "u-2", users: scene.users, session: session).unseen.isEmpty)
        scene.server.answer("GET /api/users/runner/tokens", 200, "[]")
        await model.refresh()
        #expect(model.unseen.isEmpty)
    }

    // MARK: A lock is something else

    @Test(arguments: [true, false]) func afterALockNothingOpensAgain(_ byLocking: Bool) async throws {
        let (scene, sheets, link) = try await link(), (other, model) = try await token()
        let secret = try #require(model.secret)
        // In the middle of coming back, too.
        sheets.sheet = nil
        let reads = [scene.session.reads, try other.session.reads]
        if byLocking { [scene.peers, other.peers].forEach { $0.model.lock() } } else { reads.forEach { $0.end() } }
        #expect(link.text == nil && secret.text == nil)
        sheets.sheetGone()
        #expect(sheets.sheet == nil)
        model.isFormOpen = false
        #expect(!model.comesBack())
        #expect(!model.isFormOpen)
        model.forgetSecret()
        #expect(reads.flatMap(\.unseen).isEmpty)
    }

    // MARK: With real sheets

    private struct Host: View {
        @Bindable var sheets: UserSheets
        let session: ServerSession

        var body: some View {
            Color.white.sheet(item: $sheets.sheet, onDismiss: sheets.sheetGone) { sheet in
                if let secret = sheet.secret { SecretPage(secret: secret) { sheets.sheet = nil } } else { Text(verbatim: "empty") }
            }
        }
    }

    private struct TokenHost: View {
        let model: TokensModel
        let session: ServerSession
        @State private var opened: TokensModel?

        var body: some View {
            Color.white
                .sheet(item: $opened, onDismiss: { if model.comesBack() { opened = model } }) { TokensView(model: $0, session: session) { opened = nil } }
                .onAppear { opened = model }
        }
    }

    private func isShown(_ controller: UIViewController?) -> Bool { controller.map { $0.viewIfLoaded?.window != nil && !$0.isBeingPresented && !$0.isBeingDismissed } ?? false }

    /// UIKit takes the sheet away, nothing in the app has asked for it.
    @Test func aSheetTakenAwayByUIKitComesBack() async throws {
        let (scene, sheets, secret) = try await link(), window = try show(Host(sheets: sheets, session: scene.session))
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController)
        await wait(atMost: .seconds(20)) { isShown(page.presentedViewController) }
        let first = try #require(page.presentedViewController)
        page.dismiss(animated: false)
        await wait(atMost: .seconds(20)) { page.presentedViewController !== first && isShown(page.presentedViewController) }
        #expect(sheets.sheet?.secret === secret)
        // And with the lock it stays empty.
        scene.peers.model.lock()
        page.dismiss(animated: false)
        await wait(atMost: .seconds(20)) { page.presentedViewController == nil }
        try await Task.sleep(for: .seconds(1))
        #expect(page.presentedViewController == nil)
        #expect(sheets.sheet == nil)
    }

    /// Either only the token goes, or the list with it.
    @Test(arguments: [true, false]) func aTokenTakenAwayByUIKitComesBack(_ withItsList: Bool) async throws {
        let (scene, model) = try await token(), window = try show(TokenHost(model: model, session: try scene.session))
        defer { window.isHidden = true }
        let page = try #require(window.rootViewController)
        await wait(atMost: .seconds(20)) { isShown(page.presentedViewController?.presentedViewController) }
        let list = try #require(page.presentedViewController), first = try #require(list.presentedViewController)
        (withItsList ? page : list).dismiss(animated: false)
        await wait(atMost: .seconds(20)) {
            let new = page.presentedViewController?.presentedViewController
            return new !== first && isShown(new)
        }
        #expect(model.isFormOpen)
        #expect(model.secret?.text == "nbp_made-up")
        let reads = try scene.session.reads
        #expect(reads.unseen.isEmpty)
    }
}
