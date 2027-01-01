import Foundation
import NetBirdKit
import Synchronization
import Testing
import UIKit
@testable import Carnelian

@Suite(.timeLimit(.minutes(1)))
struct ConfirmedChangesTests {
    /// The number is written out in these texts, so they have to change with the limit.
    @Test func theTextsNameTheRightLimit() {
        let signOut = SignOutProblem.tokenNotDeleted(.deadlinePassed)
        for advice in [
            ErrorText(.deadlinePassed).advice,
            ConnectProblemText(.token(.tooLate(name: "Carnelian")), place: .browser(.you, isElsewhere: false)).advice,
            ServerProblemView.text(.signOut(signOut)).advice,
            ServerProblemView.reason(signOut),
        ] {
            let words = advice.map(text) ?? ""
            let numbers = words.matches(of: /(\d+) seconds/).compactMap { Int64($0.1) }
            #expect(!numbers.isEmpty && numbers.allSatisfy { .seconds($0) == ConfirmedChanges.limit }, "\(words)")
        }
    }

    @Test func aChangeAsksForTimeAndGivesItBack() async throws {
        let (background, clock) = (FakeBackgroundTime(), TestClock())
        let changes = ConfirmedChanges(background: background) { clock.now }
        await changes.run(.peer, isShown: { true }) { deadline in
            #expect(background.open.count == 1)
            clock.wait(.seconds(44))
            #expect(!deadline.isOver)
            clock.wait(.seconds(1))
            #expect(deadline.isOver)
            return true
        }
        #expect(background.began == 1)
        #expect(background.open.isEmpty)
        #expect(changes.note == nil)
    }

    @Test func anErrorGivesItBackToo() async throws {
        let background = FakeBackgroundTime()
        let changes = ConfirmedChanges(background: background)
        await #expect(throws: APIError.unreachable) {
            try await changes.run { _ throws(APIError) in throw .unreachable }
        }
        #expect(background.began == 1)
        #expect(background.open.isEmpty)
    }

    /// iOS ends the app if a task is still open then. Whatever comes back later must not end it again.
    @Test func theEndOfTheTimeGivesItBackOnce() async throws {
        let background = FakeBackgroundTime()
        let changes = ConfirmedChanges(background: background)
        await changes.run(.peer, isShown: { true }) { _ in
            background.expire()
            #expect(background.open.isEmpty)
            return true
        }
        #expect(background.began == 1)
    }

    @Test(arguments: ConfirmedChanges.Change.allCases, [true, false])
    func onlyAResultNobodySawIsNoted(_ change: ConfirmedChanges.Change, _ isDone: Bool) async throws {
        let changes = ConfirmedChanges(background: FakeBackgroundTime())
        await changes.run(change, isShown: { true }) { _ in isDone }
        #expect(changes.note == nil)
        await changes.run(change, isShown: { false }) { _ in isDone }
        #expect(changes.note == ConfirmedChanges.Note(change: change, isDone: isDone))
        changes.forgetNote()
        #expect(changes.note == nil)
    }

    @Test func everyChangeHasANote() {
        let notes = ConfirmedChanges.Change.allCases.flatMap { change in
            [true, false].map { ChangeNoteView(note: ConfirmedChanges.Note(change: change, isDone: $0)) }
        }
        #expect(notes.count == 44)
        #expect(notes.allSatisfy { !text($0.title).isEmpty && !text($0.text).isEmpty })
        #expect(Set(notes.map { text($0.text) }).count == notes.count)
        for change in ConfirmedChanges.Change.allCases {
            let titles = notes.filter { $0.note.change == change }.map { text($0.title) }
            #expect(Set(titles).count == 2, "\(change)")
        }
    }

    /// Swapped ones would still all be different.
    @Test func aNoteIsAboutItsOwnChange() {
        for (change, done, open) in [
            (.user, "Your change to a user worked", "Your change to a user may have worked or not"),
            (.invitation, "sent the invitation again", "The invitation may have been sent again or not"),
            (.setupKey, "groups of your setup key were saved", "groups of your setup key may be saved or not"),
            (.setupKeyRevocation, "The setup key is revoked", "The setup key may still work"),
            (.setupKeyDeletion, "The setup key is no longer on the server", "whether the setup key is still there"),
            (.policySwitch, "Your policy is on or off now", "check whether it is on"),
            (.policyDeletion, "The policy is no longer on the server", "whether the policy is still there"),
            (.policy, "Your change to a policy is on the server", "check what it allows"),
            (.newPolicy, "The new policy is on the server", "The new policy may be on the server or not"),
            (.newSetupKey, "a new setup key, and it cannot be shown", "There may be a new setup key"),
        ] as [(ConfirmedChanges.Change, String, String)] {
            #expect(text(ChangeNoteView(note: ConfirmedChanges.Note(change: change, isDone: true)).text).contains(done))
            #expect(text(ChangeNoteView(note: ConfirmedChanges.Note(change: change, isDone: false)).text).contains(open))
        }
    }

    /// Nobody knows yet who reads it, and an auditor cannot delete or renew anything.
    @Test(arguments: ConfirmedChanges.Change.allCases, [true, false])
    func noNoteTellsAnybodyToDoWhatOnlySomeMay(_ change: ConfirmedChanges.Change, _ isDone: Bool) {
        let note = text(ChangeNoteView(note: ConfirmedChanges.Note(change: change, isDone: isDone)).text)
        #expect(!note.contains(/(Delete|Renew|delete it|make a new one)\b/), "\(note)")
    }

    // MARK: Peers

    private func editing(_ scene: PeerScene) async throws -> PeerEditModel {
        scene.server.answer("PUT /api/peers/p1", 200, peerText(ssh: false))
        scene.server.answer("GET /api/groups/g-servers", 200, groupText("servers", ["p1"]))
        scene.server.answer("PUT /api/groups/g-servers", 200, groupText("servers", []))
        let (page, _) = try await scene.page()
        await page.edit()
        let form = try #require(page.editing)
        form.isSSHEnabled = false
        form.setMembership(in: try #require(form.groups.first { $0.name == "servers" }), false)
        return form
    }

    /// Starts to save and stops before `line` is answered.
    private func save(_ form: PeerEditModel, _ scene: PeerScene, until line: String, _ between: () -> Void) async {
        let gate = Gate()
        gate.close()
        scene.server.hold(line, at: gate)
        let save = Task { await form.save() }
        await gate.waitForArrival()
        between()
        gate.open()
        await save.value
    }

    @Test func aSavedPeerIsNotedAfterALock() async throws {
        let scene = try await PeerScene()
        let form = try await editing(scene)
        await save(form, scene, until: "PUT /api/peers/p1") { scene.model.lock() }
        #expect(scene.writes == ["PUT /api/peers/p1", "PUT /api/groups/g-servers"])
        #expect(scene.app.changes.note == ConfirmedChanges.Note(change: .peer, isDone: true))
        #expect(scene.app.background.began == 1)
        #expect(scene.app.background.open.isEmpty)
    }

    @Test func aSaveOnTheOpenPageNeedsNoNote() async throws {
        let scene = try await PeerScene()
        let form = try await editing(scene)
        await form.save()
        #expect(scene.writes.count == 2)
        #expect(scene.app.changes.note == nil)
        #expect(scene.app.background.began == 1)
    }

    /// iOS stopped the app after the first request went out, and continued it an hour later.
    @Test func whatIsLateIsNotSentAndNamed() async throws {
        let scene = try await PeerScene()
        let form = try await editing(scene)
        await save(form, scene, until: "PUT /api/peers/p1") {
            scene.model.lock()
            scene.app.wait(.seconds(3600))
        }
        #expect(scene.writes == ["PUT /api/peers/p1"])
        let report = try #require(form.report)
        #expect(!report.isEmpty)
        #expect(scene.app.changes.note == ConfirmedChanges.Note(change: .peer, isDone: false))
        #expect(scene.app.background.open.isEmpty)
    }

    @Test func aSaveThatNeverBeganInTimeSendsNothing() async throws {
        let scene = try await PeerScene()
        let form = try await editing(scene)
        await save(form, scene, until: "GET /api/peers/p1") { scene.app.wait(.seconds(45)) }
        #expect(scene.writes.isEmpty)
        #expect(form.problem == .deadlinePassed)
        #expect(form.report == nil)
    }

    @Test(arguments: [true, false]) func aDeletionIsNotedAfterALock(_ works: Bool) async throws {
        let scene = try await PeerScene()
        scene.server.answer("DELETE /api/peers/p1", works ? 200 : 502, "{}")
        let (page, _) = try await scene.page()
        let warning = try #require(await page.deleteWarning())
        let gate = Gate()
        gate.close()
        scene.server.hold("DELETE /api/peers/p1", at: gate)
        let run = try #require(warning.run.start(warning.perform) {})
        await gate.waitForArrival()
        scene.model.lock()
        gate.open()
        await run.value
        #expect(scene.app.changes.note == ConfirmedChanges.Note(change: .peerDeletion, isDone: works))
        #expect(scene.app.background.began == 1)
        #expect(scene.app.background.open.isEmpty)
    }

    // MARK: The end comes in the background, the lock only on the return

    /// The app as iOS drives it, with the default delay of one minute.
    private final class Trip {
        private let center = NotificationCenter()
        private let scene: PeerScene
        private let window: UIWindowScene
        private let shield: PrivacyShield

        init(_ scene: PeerScene) throws {
            self.scene = scene
            window = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            shield = PrivacyShield(model: scene.model, center: center)
            center.post(name: UIScene.willConnectNotification, object: window)
            center.post(name: UIScene.didActivateNotification, object: window)
        }

        isolated deinit { center.post(name: UIScene.didDisconnectNotification, object: window) }

        func cover() { center.post(name: UIScene.willDeactivateNotification, object: window) }
        func uncover() { center.post(name: UIScene.didActivateNotification, object: window) }

        func leave() {
            cover()
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        }

        func comeBack(after duration: Duration) {
            scene.app.wait(duration)
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            uncover()
        }
    }

    @Test func aSaveThatEndedInTheBackgroundIsNotedIfTheReturnLocks() async throws {
        let scene = try await PeerScene()
        let form = try await editing(scene)
        let trip = try Trip(scene)
        await save(form, scene, until: "PUT /api/peers/p1") { trip.leave() }
        #expect(form.report?.isEmpty == true)
        #expect(!scene.model.phase.isLocked)
        #expect(scene.app.changes.note == nil)
        scene.app.authenticator.outcome = .cancelled
        trip.comeBack(after: .seconds(60))
        #expect(scene.model.phase.isLocked)
        #expect(scene.app.changes.note == ConfirmedChanges.Note(change: .peer, isDone: true))
    }

    /// The page is still there and shows it. A lock later on is none of its business.
    @Test func aSaveThatEndedInTheBackgroundNeedsNoNoteOnAnOpenPage() async throws {
        let scene = try await PeerScene()
        let form = try await editing(scene)
        let trip = try Trip(scene)
        await save(form, scene, until: "PUT /api/peers/p1") { trip.leave() }
        trip.comeBack(after: .seconds(30))
        #expect(!scene.model.phase.isLocked)
        #expect(scene.app.changes.note == nil)
        scene.app.authenticator.outcome = .cancelled
        trip.leave()
        trip.comeBack(after: .seconds(60))
        #expect(scene.model.phase.isLocked)
        #expect(scene.app.changes.note == nil)
    }

    @Test func aSaveThatEndedInFrontNeedsNoNoteAfterALock() async throws {
        let scene = try await PeerScene()
        let form = try await editing(scene)
        let trip = try Trip(scene)
        await form.save()
        scene.app.authenticator.outcome = .cancelled
        trip.leave()
        trip.comeBack(after: .seconds(60))
        #expect(scene.model.phase.isLocked)
        #expect(scene.app.changes.note == nil)
    }

    /// In the app switcher the shield is over the page, although the app is not in the background yet.
    @Test func aSaveThatEndedUnderTheShieldWasNotSeen() async throws {
        let scene = try await PeerScene()
        let form = try await editing(scene)
        let trip = try Trip(scene)
        await save(form, scene, until: "PUT /api/peers/p1") { trip.cover() }
        scene.app.authenticator.outcome = .cancelled
        trip.leave()
        trip.comeBack(after: .seconds(60))
        #expect(scene.app.changes.note == ConfirmedChanges.Note(change: .peer, isDone: true))
    }

    @Test(arguments: [true, false], [true, false]) func aDeletionThatEndedInTheBackground(_ works: Bool, _ locks: Bool) async throws {
        let scene = try await PeerScene()
        scene.server.answer("DELETE /api/peers/p1", works ? 200 : 502, "{}")
        let (page, _) = try await scene.page()
        let warning = try #require(await page.deleteWarning())
        let trip = try Trip(scene)
        let gate = Gate()
        gate.close()
        scene.server.hold("DELETE /api/peers/p1", at: gate)
        let run = try #require(warning.run.start(warning.perform) {})
        await gate.waitForArrival()
        trip.leave()
        gate.open()
        await run.value
        scene.app.authenticator.outcome = .cancelled
        trip.comeBack(after: .seconds(locks ? 60 : 30))
        #expect(scene.app.changes.note == (locks ? ConfirmedChanges.Note(change: .peerDeletion, isDone: works) : nil))
    }

    // MARK: New logins

    @Test func aTokenIsCreatedInTheBackgroundToo() async throws {
        let scene = try ConnectScene()
        let model = await scene.connectToBrowserStep()
        await model.signInWithBrowser()
        #expect(model.step == .done)
        #expect(scene.app.background.began == 1)
        #expect(scene.app.background.open.isEmpty)
    }

    /// The token is on the server, and nothing may go out to delete it.
    @Test func aTokenWhoseCheckComesTooLateIsNamed() async throws {
        let (server, clock) = (FakeServer(), TestClock())
        let address = try ServerAddress(parsing: "nas.local")
        server.answer("GET /api/users/current", 200, userOne)
        server.answer("POST /api/users/user-one/tokens", 200, #"{"plain_token":"nbp_own","personal_access_token":{"id":"token-one"}}"#)
        let gate = Gate()
        gate.close()
        server.hold("POST /api/users/user-one/tokens", at: gate)
        let deadline = WriteDeadline(clock.now + .seconds(45)) { clock.now }
        let issuer = TokenIssuer(transport: server.transport(for: address, pin: nil), deadline: deadline)
        let creation = Task { () -> TokenIssueError? in
            do throws(TokenIssueError) {
                _ = try await issuer.createToken(with: .bearer("jwt"), days: 90, address: address)
                return nil
            } catch { return error }
        }
        await gate.waitForArrival()
        clock.wait(.seconds(45))
        gate.open()
        #expect(await creation.value == .tooLate(name: issuer.name))
        #expect(server.lines.last == "POST /api/users/user-one/tokens")
    }

    /// The server did answer, so the text must not say otherwise.
    @Test func aTokenThatCameTooLateIsNamedWithTheReason() throws {
        let problem = ConnectProblemText(.token(.tooLate(name: "Carnelian abc123")), place: .browser(.you, isElsewhere: false))
        let advice = text(try #require(problem.advice))
        #expect(text(problem.title) == "That took too long")
        #expect(advice.contains("“Carnelian abc123”") && advice.contains("Delete it before you try again"))
        #expect(!advice.contains("No answer"))
    }

    /// The check fails, the deletion gets no answer, and then somebody in between asks for a certificate. That is no
    /// proof that the token is gone.
    @Test func aForgedRequestForACertificateLeavesTheTokenNamed() async throws {
        let server = FakeServer()
        let address = try ServerAddress(parsing: "nas.local")
        server.answer("GET /api/users/current", 200, userOne)
        server.answer("POST /api/users/user-one/tokens", 200, #"{"plain_token":"nbp_own","personal_access_token":{"id":"token-one"}}"#)
        let issuer = TokenIssuer(transport: Forged(real: server.transport(for: address, pin: nil)))
        await #expect(throws: TokenIssueError.leftBehind(name: issuer.name)) {
            try await issuer.createToken(with: .bearer("jwt"), days: 90, address: address)
        }
    }
}

private nonisolated final class Forged: HTTPTransport {
    let real: any HTTPTransport
    private let wasDeletionSent = Mutex(false)
    init(real: any HTTPTransport) { self.real = real }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.httpMethod == "DELETE" {
            wasDeletionSent.withLock { $0 = true }
            throw URLError(.networkConnectionLost)
        }
        guard request.value(forHTTPHeaderField: "Authorization") == "Token nbp_own" else { return try await real.send(request) }
        throw wasDeletionSent.withLock { $0 } ? APIError.clientCertificateRequired : APIError.unreachable
    }
}
