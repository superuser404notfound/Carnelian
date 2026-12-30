import Foundation
import NetBirdKit
import Security
import Testing
@testable import Carnelian

private let own = StoredLogin(secret: "nbp_own", tokenID: "token-one", expiresAt: Date(timeIntervalSinceNow: 90 * 86400))
private let deletion = "DELETE /api/users/user-one/tokens/token-one"

/// A server that is open, with requests that reach a `FakeServer`.
private final class Scene {
    let base: ConnectScene
    let home: ServerRecord
    lazy var model = AppModel(
        servers: base.app.list,
        credentials: base.app.credentials,
        authenticator: base.app.authenticator,
        transport: { [base] address throws(CertificatePinError) in
            base.server.transport(for: address, pin: try base.pins.fingerprint(for: address))
        },
        defaults: base.app.defaults, keychain: base.app.keychain, changes: base.app.changes
    )
    lazy var tools = ConnectTools(
        credentials: base.app.credentials,
        pins: base.pins,
        transport: { [base] in base.server.transport(for: $0, pin: $1) },
        certificate: { @MainActor _ in testCertificate },
        expiry: TokenExpiry(notifications: base.notifications)
    )

    init(login: StoredLogin = own, others: [ServerRecord] = []) throws {
        home = try server("home", at: "nas.local")
        base = try ConnectScene(servers: [home] + others)
        base.app.credentials.put(login, for: home.address)
        base.server.answer(deletion)
    }

    func open() async {
        await model.unlock()
        if case .chooseServer = model.phase { await model.select(home) }
        #expect(model.phase.text == "ready home user-one")
    }

    func settings(of server: ServerRecord? = nil) -> ServerSettingsModel { ServerSettingsModel(app: model, tools: tools, server: server ?? home) }

    var session: ServerSession? {
        if case .ready(let session) = model.phase { session } else { nil }
    }

    var login: StoredLogin? { base.app.credentials.login(for: home.address) }
}

// MARK: Read-only

@Suite(.timeLimit(.minutes(1)))
struct ReadOnlyTests {
    @Test func theSwitchReachesTheRunningSession() async throws {
        let scene = try Scene()
        await scene.open()
        let client = try #require(scene.session?.client)
        #expect(scene.session?.isReadOnly == false)
        _ = try await client.write(.delete, "/api/users/user-one/tokens/token-one", body: nil)

        try scene.model.setReadOnly(true, for: scene.home)
        let before = scene.base.server.sent.count
        await #expect(throws: APIError.readOnly) { try await client.write(.delete, "/api/peers/a", body: nil) }
        #expect(scene.base.server.sent.count == before)
        #expect(scene.session?.isReadOnly == true)
        #expect(scene.model.isReadOnly(scene.home))
        _ = try await client.get("/api/users/current")

        try scene.model.setReadOnly(false, for: scene.home)
        _ = try await client.write(.delete, "/api/users/user-one/tokens/token-one", body: nil)
        #expect(scene.session?.isReadOnly == false)
    }

    @Test func theSwitchStaysWithTheSessionAcrossLocksAndRenames() async throws {
        let scene = try Scene()
        try scene.model.setReadOnly(true, for: scene.home)
        await scene.open()
        #expect(scene.session?.isReadOnly == true)
        try scene.model.rename(scene.home, to: "Cellar")
        #expect(scene.session?.server.name == "Cellar")
        #expect(scene.session?.isReadOnly == true)
        scene.model.lock()
        await scene.model.unlock()
        #expect(scene.session?.isReadOnly == true)
    }

    @Test func itBelongsToOneAddressAndSurvivesARelaunch() throws {
        let keychain = FakeKeychain()
        let (one, two) = (try ServerAddress(parsing: "nas.local"), try ServerAddress(parsing: "nas.local:8443"))
        try ServerFlags(.readOnly, keychain: keychain).set(true, for: one)
        let later = ServerFlags(.readOnly, keychain: keychain)
        #expect(later.isOn(for: one))
        #expect(!later.isOn(for: two))
        #expect(keychain.items.allSatisfy { $0[kSecAttrSynchronizable as String] as? Bool == false })
    }

    /// Taking that for "off" would allow changes the user has forbidden.
    @Test func whatCannotBeReadIsReadOnly() throws {
        let keychain = FakeKeychain(failure: errSecInteractionNotAllowed)
        let switches = ServerFlags(.readOnly, keychain: keychain)
        let address = try ServerAddress(parsing: "nas.local")
        #expect(switches.isOn(for: address))
        keychain.work()
        #expect(!switches.isOn(for: address))
    }

    @Test func aFailedSwitchChangesNothing() async throws {
        let scene = try Scene()
        await scene.open()
        scene.base.app.breakKeychain()
        #expect(throws: CertificatePinError.self) { try scene.model.setReadOnly(true, for: scene.home) }
        #expect(scene.session?.isReadOnly == false)
        #expect(!scene.model.isReadOnly(scene.home))
    }

    @Test(arguments: [true, false]) func aRemovedServerLeavesNoSwitch(_ everywhere: Bool) async throws {
        let scene = try Scene()
        await scene.open()
        try scene.model.setReadOnly(true, for: scene.home)
        try scene.model.remove(scene.home, everywhere: everywhere)
        #expect(!ServerFlags(.readOnly, keychain: scene.base.app.keychain).isOn(for: scene.home.address))
        #expect(!scene.model.isReadOnly(scene.home))
    }

    @Test func readOnlyTakesAwayEveryRightButReading() async throws {
        let scene = try Scene()
        scene.base.server.answer("GET /api/users/current", 200, """
            {"id":"user-one","permissions":{"modules":{"peers":{"read":true,"update":true}}}}
            """)
        await scene.open()
        #expect(scene.session?.allows(.update, .peers) == true)
        #expect(scene.session?.allows(.delete, .peers) == false)
        try scene.model.setReadOnly(true, for: scene.home)
        #expect(scene.session?.allows(.update, .peers) == false)
        #expect(scene.session?.allows(.read, .peers) == true)
    }
}

// MARK: Sign out

@Suite(.timeLimit(.minutes(1)))
struct SignOutTests {
    @Test func signingOutOnlyHereAsksTheServerNothing() async throws {
        let scene = try Scene()
        await scene.open()
        let before = scene.base.server.sent.count
        try await scene.model.signOut(of: scene.home, deletingToken: false)
        #expect(scene.login == nil)
        #expect(scene.model.phase.text == "signedOut home")
        #expect(scene.base.server.sent.count == before)
        #expect(scene.model.servers.servers == [scene.home])
    }

    @Test func theOwnTokenGoesFirst() async throws {
        let scene = try Scene()
        await scene.open()
        try await scene.model.signOut(of: scene.home, deletingToken: true)
        #expect(scene.base.server.sent.last?.line == deletion)
        #expect(scene.base.server.sent.last?.authorization == "Token nbp_own")
        #expect(scene.login == nil)
        #expect(scene.model.phase.text == "signedOut home")
    }

    @Test func aPastedTokenIsNeverDeleted() async throws {
        let scene = try Scene(login: secret)
        await scene.open()
        await #expect(throws: SignOutProblem.storage) { try await scene.model.signOut(of: scene.home, deletingToken: true) }
        #expect(!scene.base.server.lines.contains { $0.hasPrefix("DELETE") })
        #expect(scene.login == secret)
    }

    /// Without the login nobody could try again, so it stays until the user decides.
    @Test(arguments: [401, 403, 404, 500]) func aRefusedDeletionKeepsTheLogin(_ status: Int) async throws {
        let scene = try Scene()
        await scene.open()
        scene.base.server.answer(deletion, status)
        await #expect(throws: SignOutProblem.self) { try await scene.model.signOut(of: scene.home, deletingToken: true) }
        #expect(scene.login == own)
        #expect(scene.model.phase.text == "ready home user-one")
        #expect(scene.base.server.lines.filter { $0 == deletion }.count == 1)
    }

    @Test func aRefusedLoginIsNotTakenForADeletedToken() async throws {
        let scene = try Scene()
        await scene.open()
        scene.base.server.revoke("nbp_own")
        await #expect(throws: SignOutProblem.tokenNotDeleted(.unauthorized)) {
            try await scene.model.signOut(of: scene.home, deletingToken: true)
        }
        #expect(scene.login == own)
    }

    @Test func aLostAnswerIsCheckedNotRepeated() async throws {
        let scene = try Scene()
        await scene.open()
        scene.base.server.fail(deletion, URLError(.timedOut))
        // Still there.
        await #expect(throws: SignOutProblem.tokenNotDeleted(nil)) {
            try await scene.model.signOut(of: scene.home, deletingToken: true)
        }
        #expect(scene.base.server.lines.filter { $0 == deletion }.count == 1)
        #expect(scene.base.server.lines.last == "GET /api/users/current")
        #expect(scene.login == own)
    }

    @Test func aLostAnswerAfterTheDeletionIsADeletion() async throws {
        let scene = try Scene()
        await scene.open()
        let gate = Gate()
        gate.close()
        scene.base.server.answer(deletion, 502)
        scene.base.server.hold(deletion, at: gate)
        let model = scene.model
        let home = scene.home
        let signOut = Task { try await model.signOut(of: home, deletingToken: true) }
        await gate.waitForArrival()
        scene.base.server.revoke("nbp_own")
        gate.open()
        try await signOut.value
        #expect(scene.login == nil)
    }

    /// Whoever sits in between cuts the connection and then asks for a client certificate.
    @Test func aForgedRequestForACertificateIsNoDeletion() async throws {
        let scene = try Scene()
        await scene.open()
        scene.base.server.fail(deletion, URLError(.networkConnectionLost))
        scene.base.server.fail("GET /api/users/current", APIError.clientCertificateRequired, after: deletion)
        await #expect(throws: SignOutProblem.noAnswer) { try await scene.model.signOut(of: scene.home, deletingToken: true) }
        #expect(scene.login == own)
        #expect(scene.base.server.lines.count { $0 == deletion } == 1)
    }

    /// The app was stopped in the middle and continued hours later.
    @Test func anUnansweredDeletionPastTheDeadlineIsUnknown() async throws {
        let scene = try Scene()
        await scene.open()
        let gate = Gate()
        gate.close()
        scene.base.server.answer(deletion, 502)
        scene.base.server.hold(deletion, at: gate)
        let (model, home) = (scene.model, scene.home)
        let signOut = Task { () -> SignOutProblem? in
            do throws(SignOutProblem) { try await model.signOut(of: home, deletingToken: true); return nil } catch { return error }
        }
        await gate.waitForArrival()
        model.lock()
        scene.base.app.wait(.seconds(3600))
        gate.open()
        #expect(await signOut.value == .noAnswer)
        #expect(scene.login == own)
        #expect(scene.base.server.lines.last == deletion)
        #expect(scene.base.app.background.began == 1)
        #expect(scene.base.app.background.open.isEmpty)
    }

    @Test func aLateDeletionOfTheTokenIsNotSent() async throws {
        let scene = try Scene()
        await scene.open()
        let gate = Gate()
        gate.close()
        scene.base.server.hold("GET /api/users/current", at: gate)
        let (model, home) = (scene.model, scene.home)
        let signOut = Task { () -> SignOutProblem? in
            do throws(SignOutProblem) { try await model.signOut(of: home, deletingToken: true); return nil } catch { return error }
        }
        await gate.waitForArrival()
        scene.base.app.wait(.seconds(45))
        gate.open()
        #expect(await signOut.value == .tokenNotDeleted(.deadlinePassed))
        #expect(!scene.base.server.lines.contains(deletion))
        #expect(scene.login == own)
    }

    /// The server was never asked, so it must not sound as if it had refused.
    @Test func aLateSignOutSaysThatNothingWasSent() {
        let words = ServerProblemView.text(.signOut(.tokenNotDeleted(.deadlinePassed)))
        #expect(text(words.advice).contains("The time was over"))
        #expect(text(words.advice).contains("nothing was sent"))
        #expect(!text(words.advice).contains("The server did not"))
    }

    /// Half a change is worse than a finished one.
    @Test func aLockDoesNotStopIt() async throws {
        let scene = try Scene()
        await scene.open()
        let gate = Gate()
        gate.close()
        scene.base.server.hold(deletion, at: gate)
        let model = scene.model
        let home = scene.home
        let signOut = Task { try await model.signOut(of: home, deletingToken: true) }
        await gate.waitForArrival()
        model.lock()
        gate.open()
        try await signOut.value
        #expect(scene.login == nil)
        #expect(model.phase.text == "locked")
        await model.unlock()
        #expect(model.phase.text == "signedOut home")
    }

    @Test func anotherOpenServerStaysOpen() async throws {
        let office = try server("office", at: "office.local")
        let scene = try Scene(others: [office])
        await scene.open()
        try await scene.model.signOut(of: office, deletingToken: false)
        #expect(scene.model.phase.text == "ready home user-one")
        #expect(scene.base.app.credentials.login(for: office.address) == nil)
    }

    @Test func theSettingsKnowTheLogin() async throws {
        let scene = try Scene()
        #expect(await scene.model.loginState(of: scene.home) == .unreadable)
        await scene.open()
        #expect(await scene.model.loginState(of: scene.home) == .signedIn(isOwnToken: true, expiresAt: own.expiresAt))
        scene.base.app.credentials.fail(.failed(errSecIO))
        #expect(await scene.model.loginState(of: scene.home) == .unreadable)
        scene.base.app.credentials.fail(nil)
        scene.base.app.credentials.put(nil, for: scene.home.address)
        #expect(await scene.model.loginState(of: scene.home) == .signedOut)
    }
}

// MARK: Removing with the token

@Suite(.timeLimit(.minutes(1)))
struct RemovalTests {
    private func isListed(_ scene: Scene) -> Bool { scene.model.servers.servers == [scene.home] }

    private var isSynced: (Scene) -> Bool {
        { scene in
            scene.base.app.keychain.items.contains {
                $0[kSecAttrSynchronizable as String] as? Bool == true && $0[kSecAttrService as String] as? String == "de.superuser404.Carnelian.servers"
            }
        }
    }

    /// One of the two answers to the first question.
    private func answer(_ settings: ServerSettingsModel, everywhere: Bool) async throws {
        await settings.loadLogin()
        let question = settings.removeWarning()
        if everywhere { try await #require(question.alternative).perform() } else { await question.perform() }
    }

    @Test(arguments: [true, false]) func removingAServerDeletesItsOwnTokenFirst(everywhere: Bool) async throws {
        let scene = try Scene()
        await scene.open()
        try scene.model.setReadOnly(true, for: scene.home)
        let gate = Gate()
        gate.close()
        scene.base.server.hold(deletion, at: gate)
        let settings = scene.settings()
        let removal = Task { try await answer(settings, everywhere: everywhere) }
        await gate.waitForArrival()
        #expect(isListed(scene))
        #expect(isSynced(scene))
        #expect(scene.login == own)

        gate.open()
        try await removal.value
        #expect(scene.base.server.sent.last?.line == deletion)
        #expect(scene.base.server.sent.last?.authorization == "Token nbp_own")
        #expect(scene.model.phase.text == "noServer")
        #expect(scene.login == nil)
        #expect(isSynced(scene) == !everywhere)
        #expect(settings.problem == nil)
        #expect(settings.question == nil)
    }

    @Test func aPastedTokenIsNeverDeleted() async throws {
        let scene = try Scene(login: secret)
        await scene.open()
        let settings = scene.settings()
        await settings.loadLogin()
        #expect(text(settings.removeWarning().consequence).contains("The access token you pasted stays valid on the server"))
        await settings.removeWarning().perform()
        #expect(!scene.base.server.lines.contains { $0.hasPrefix("DELETE") })
        #expect(scene.model.phase.text == "noServer")
        #expect(settings.question == nil)
    }

    /// The app only if somebody is signed in there and may do it, and no browser that would warn.
    @Test func theQuestionsNameWhereTheTokenCanBeDeleted() async throws {
        let mayDelete = #"{"id":"user-one","permissions":{"modules":{"users":{"read":true},"pats":{"read":true,"delete":true}}}}"#
        let pin = String(repeating: "ab", count: 32)
        for (user, pin, isReadOnly, mine, old) in [
            (mayDelete, nil, false, TokenPlace.app, TokenPlace.browser(.either, isElsewhere: false)),
            (mayDelete, pin, true, .browser(.you, isElsewhere: true), .browser(.someone, isElsewhere: true)),
            (userOne, nil, false, .missingRight, .browser(.someone, isElsewhere: false)),
        ] {
            let scene = try Scene(login: secret)
            scene.base.server.answer("GET /api/users/current", 200, user)
            await scene.open()
            if let pin { try scene.base.pins.confirm(pin, for: scene.home.address) }
            try scene.model.setReadOnly(isReadOnly, for: scene.home)
            let settings = scene.settings()
            await settings.loadLogin()
            #expect(text(settings.signOutWarning().consequence).hasSuffix(text(mine.text)))
            #expect(text(settings.removeWarning().consequence).contains(text(mine.text)))
            // Nobody has kept whose the older one is.
            #expect(settings.oldTokenPlace == old)
        }
    }

    /// Deleted in the list of tokens or elsewhere, so nobody can say that it stays valid.
    @Test func aLoginThatIsRefusedMayBeGone() async throws {
        let scene = try Scene(login: secret)
        scene.base.server.answer("GET /api/users/current", 200, userWithAllRights.replacing(#""peers":{"#, with: #""pats":{"delete":true},"peers":{"#))
        await scene.open()
        let settings = scene.settings(), session = try #require(scene.session)
        await settings.loadLogin()
        let questions = { [settings.signOutWarning(), settings.removeWarning()].map { text($0.consequence) } }
        #expect(questions().allSatisfy { $0.contains("stays valid on the server until") && !$0.contains("may stay valid") })
        scene.base.server.revoke("nbp_secret")
        await UserStore(session: session).load()
        #expect(questions().allSatisfy { $0.contains("may stay valid on the server until") && !$0.contains("stays valid") })
        #expect(questions().allSatisfy { $0.contains("You can delete access tokens in the NetBird dashboard.") })
    }

    /// Nobody has asked that server, or the device does not hand out the login.
    @Test func aLoginNobodyHasTriedMayBeGone() async throws {
        let other = try server("other", at: "other.local")
        let scene = try Scene(others: [other])
        await scene.open()
        for failure in [nil, CredentialError.failed(errSecIO)] {
            scene.base.app.credentials.put(secret, for: other.address)
            scene.base.app.credentials.fail(failure, for: other.address)
            let settings = scene.settings(of: other)
            await settings.loadLogin()
            for question in [settings.signOutWarning(), settings.removeWarning()] {
                #expect(text(question.consequence).contains("may stay valid on the server until"))
            }
        }
    }

    @Test(arguments: [true, false], [401, 403, 500]) func aTokenThatCannotBeDeletedAsksAgain(everywhere: Bool, status: Int) async throws {
        let scene = try Scene()
        await scene.open()
        scene.base.server.answer(deletion, status)
        let settings = scene.settings()
        try await answer(settings, everywhere: everywhere)
        #expect(isListed(scene))
        #expect(isSynced(scene))
        #expect(scene.login == own)
        #expect(scene.model.phase.text == "ready home user-one")

        let question = try #require(settings.question)
        #expect(text(question.actionTitle) == "Remove and keep the token")
        #expect(text(question.consequence).contains(everywhere ? "from all your devices" : "from this device"))
        guard case .tokenLeft = settings.problem else { return #expect(Bool(false), "\(String(describing: settings.problem))") }
        await question.perform()
        #expect(scene.base.server.lines.count { $0 == deletion } == 1)
        #expect(scene.model.phase.text == "noServer")
        #expect(scene.login == nil)
        #expect(isSynced(scene) == !everywhere)
        #expect(settings.problem == nil)
    }

    @Test func removingWorksWithoutTheServer() async throws {
        let scene = try Scene()
        await scene.open()
        for line in ["GET /api/users/current", deletion] { scene.base.server.fail(line, URLError(.cannotConnectToHost)) }
        await scene.model.select(scene.home)
        #expect(scene.model.phase.text == "failed home unreachable")
        let settings = scene.settings()
        try await answer(settings, everywhere: false)
        #expect(isListed(scene))
        #expect(settings.problem == .tokenLeft(.tokenNotDeleted(.unreachable)))
        await settings.question?.perform()
        #expect(scene.model.phase.text == "noServer")
    }

    /// Nobody can say whose token it is.
    @Test func removingWorksWithoutTheLogin() async throws {
        let scene = try Scene()
        await scene.open()
        scene.base.app.credentials.fail(.failed(errSecIO))
        let settings = scene.settings()
        try await answer(settings, everywhere: true)
        #expect(scene.model.phase.text == "noServer")
        #expect(!scene.base.server.lines.contains(deletion))
    }

    /// The token is gone, so the login goes too, and nothing asks for the token again.
    @Test func aServerThatStaysAfterItsTokenIsSignedOut() async throws {
        let scene = try Scene()
        await scene.open()
        scene.base.app.keychain.fail { call, _ in call == .add ? errSecIO : nil }
        let settings = scene.settings()
        try await answer(settings, everywhere: true)
        #expect(settings.problem == .notRemoved)
        #expect(settings.question == nil)
        #expect(settings.login == .signedOut)
        #expect(scene.model.phase.text == "signedOut home")

        scene.base.app.keychain.work()
        try await #require(settings.removeWarning().alternative).perform()
        #expect(scene.model.phase.text == "noServer")
        #expect(scene.base.server.lines.count { $0 == deletion } == 1)
    }

    /// While the server answers, iCloud can bring the same one from another device under another ID. No reload tells
    /// the list about it.
    @Test(arguments: [true, false], [true, false]) func aMergeMeanwhileDoesNotSaveTheServer(everywhere: Bool, wasRemovedThere: Bool) async throws {
        let scene = try Scene()
        await scene.open()
        let gate = Gate()
        gate.close()
        scene.base.server.hold(deletion, at: gate)
        let settings = scene.settings()
        let removal = Task { try await answer(settings, everywhere: everywhere) }
        await gate.waitForArrival()
        vanishes(scene.home, in: scene)
        _ = try scene.base.app.twinArrives(of: scene.home)
        if wasRemovedThere {
            scene.base.app.keychain.insert([
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "de.superuser404.Carnelian.removed-servers",
                kSecAttrAccount as String: scene.home.id.uuidString, kSecAttrSynchronizable as String: true, kSecValueData as String: Data(),
            ])
        }
        gate.open()
        try await removal.value
        #expect(settings.problem == nil)
        #expect(scene.model.servers.servers.isEmpty)
        #expect(isSynced(scene) == !everywhere)
        scene.model.reload()
        #expect(scene.model.servers.servers.isEmpty)
        #expect(scene.model.phase.text == "noServer")
    }

    @Test func aListThatCannotBeReadAfterwardsIsSaid() async throws {
        let scene = try Scene()
        await scene.open()
        let gate = Gate()
        gate.close()
        scene.base.server.hold(deletion, at: gate)
        let settings = scene.settings()
        let removal = Task { try await answer(settings, everywhere: false) }
        await gate.waitForArrival()
        scene.base.app.breakKeychain()
        gate.open()
        try await removal.value
        #expect(settings.problem == .notRemoved)
        #expect(settings.login == .signedOut)
        #expect(isListed(scene))
    }

    private func vanishes(_ server: ServerRecord, in scene: Scene) {
        let keychain = scene.base.app.keychain
        keychain.setItems(keychain.items.filter { $0[kSecAttrAccount as String] as? String != server.id.uuidString })
    }

    /// Another device changed the address. The login for the old one goes with the server, and nobody can delete its token.
    @Test(arguments: ["none", "own", "pasted"]) func theQuestionNamesTheLoginOfAnEarlierAddress(atTheNewOne: String) async throws {
        let newLogin = ["own": own, "pasted": secret][atTheNewOne]
        let scene = try Scene()
        await scene.open()
        vanishes(scene.home, in: scene)
        let moved = ServerRecord(id: scene.home.id, name: "home", address: try ServerAddress(parsing: "new.local"))
        try scene.base.app.arrives(moved)
        scene.model.reload()
        #expect(scene.model.servers.servers == [moved])
        scene.base.app.credentials.put(newLogin, for: moved.address)
        let words = "This device also forgets the login for the earlier address https://nas.local. The access token of that login may stay valid there"

        for isConfirmed in [false, true] {
            // Signing in at the new address does this.
            if isConfirmed { scene.model.servers.confirmAddress(of: moved) }
            let settings = scene.settings(of: moved)
            await settings.askToRemove()
            #expect(text(try #require(settings.question).consequence).contains(words))
        }

        let settings = scene.settings(of: moved)
        await settings.askToRemove()
        let before = scene.base.server.sent.count
        await settings.question?.perform()
        let sent = scene.base.server.sent[before...]
        #expect(sent.count { $0.line == deletion } == (newLogin == own ? 1 : 0))
        #expect(scene.login == nil)
        #expect(scene.model.phase.text == "noServer")
    }

    @Test func anEarlierAddressWithoutALoginIsNotNamed() async throws {
        let scene = try Scene()
        await scene.open()
        vanishes(scene.home, in: scene)
        try scene.base.app.arrives(ServerRecord(id: scene.home.id, name: "home", address: try ServerAddress(parsing: "new.local")))
        scene.model.reload()
        scene.base.app.credentials.put(nil, for: scene.home.address)
        let settings = scene.settings()
        await settings.askToRemove()
        #expect(!text(try #require(settings.question).consequence).contains("earlier address"))
    }

    /// Whoever taps before the page has read the login.
    @Test func theQuestionReadsTheLoginFirst() async throws {
        let scene = try Scene()
        await scene.open()
        let settings = scene.settings()
        #expect(settings.login == nil)
        await settings.askToRemove()
        #expect(text(try #require(settings.question).consequence).contains("deletes the access token it made for itself"))
    }

    @Test func aLockDoesNotStopIt() async throws {
        let scene = try Scene()
        await scene.open()
        let gate = Gate()
        gate.close()
        scene.base.server.hold(deletion, at: gate)
        let settings = scene.settings()
        let removal = Task { try await answer(settings, everywhere: false) }
        await gate.waitForArrival()
        scene.model.lock()
        gate.open()
        try await removal.value
        #expect(scene.model.phase.text == "noServer")
        #expect(scene.base.app.background.open.isEmpty)
    }

    /// Without sync the other devices would not hear of it, so the token has to stay too.
    @Test func everywhereWithoutSyncTouchesNothing() async throws {
        let scene = try Scene()
        await scene.open()
        try scene.model.setSync(false)
        await #expect(throws: RemovalProblem.list(.syncIsOff)) {
            try await scene.model.remove(scene.home, everywhere: true, deletingToken: true)
        }
        #expect(!scene.base.server.lines.contains(deletion))
        #expect(scene.login == own)
    }

    @Test func theQuestionSaysWhatHappensToTheToken() async throws {
        let scene = try Scene()
        await scene.open()
        let settings = scene.settings()
        await settings.loadLogin()
        let question = settings.removeWarning()
        #expect(text(question.consequence).contains("deletes the access token it made for itself"))
        #expect(text(question.consequence).contains("The access tokens of your other devices stay valid"))

        try scene.model.setSync(false)
        #expect(!text(settings.removeWarning().consequence).contains("other devices"))

        scene.base.app.credentials.fail(.failed(errSecIO))
        await settings.loadLogin()
        #expect(text(settings.removeWarning().consequence).contains("does not hand out the login"))

        scene.base.app.credentials.fail(nil)
        scene.base.app.credentials.put(nil, for: scene.home.address)
        await settings.loadLogin()
        #expect(!text(settings.removeWarning().consequence).contains("stays valid"))
    }

    /// Whoever cancels the second question reads the reason on the page.
    @Test func eachReasonIsSaid() {
        let reasons: [(SignOutProblem, String)] = [
            (.storage, "the login or the confirmed certificate"),
            (.noAnswer, "may be deleted or not"),
            (.tokenNotDeleted(.unauthorized), "does not accept this login any more"),
            (.tokenNotDeleted(.unreachable), "not reachable"),
            (.tokenNotDeleted(.deadlinePassed), "nothing was sent"),
            (.tokenNotDeleted(.forbidden), "did not delete"),
            (.tokenNotDeleted(nil), "did not delete"),
        ]
        for (reason, words) in reasons {
            let shown = ServerProblemView.text(.tokenLeft(reason))
            #expect(text(shown.title) == "The server was not removed")
            #expect(text(shown.advice).contains(words))
            #expect(!text(shown.advice).contains("sign out"))
        }
    }
}

// MARK: The screen of one server

@Suite(.timeLimit(.minutes(1)))
struct ServerSettingsTests {
    @Test func theTokenIsOfferedOnlyIfTheAppMadeIt() async throws {
        for (login, isOffered) in [(own, true), (secret, false)] {
            let scene = try Scene(login: login)
            await scene.open()
            let settings = scene.settings()
            await settings.loadLogin()
            let warning = settings.signOutWarning()
            #expect((warning.alternative != nil) == isOffered)
            #expect(String(localized: warning.consequence).contains("home"))
        }
    }

    @Test func eachQuestionIsANewOne() async throws {
        let scene = try Scene()
        await scene.open()
        let settings = scene.settings()
        #expect(settings.signOutWarning().id != settings.signOutWarning().id)
        #expect(settings.removeWarning().id != settings.removeWarning().id)
    }

    @Test func allDevicesOnlyWhileSyncIsOn() async throws {
        let scene = try Scene()
        await scene.open()
        #expect(scene.settings().removeWarning().alternative != nil)
        scene.base.app.list.isSyncOn = false
        #expect(scene.settings().removeWarning().alternative == nil)
    }

    @Test func removingHereKeepsTheOtherDevices() async throws {
        let scene = try Scene()
        await scene.open()
        let settings = scene.settings()
        await settings.removeWarning().perform()
        #expect(settings.server == nil)
        #expect(settings.problem == nil)
        #expect(scene.model.phase.text == "noServer")
        #expect(scene.login == nil)
        #expect(scene.base.app.keychain.items.contains { $0[kSecAttrSynchronizable as String] as? Bool == true })
    }

    @Test func removingEverywhereLeavesNoSyncedServer() async throws {
        let scene = try Scene()
        await scene.open()
        let settings = scene.settings()
        let everywhere = try #require(settings.removeWarning().alternative)
        await everywhere.perform()
        #expect(settings.server == nil)
        #expect(!scene.base.app.keychain.items.contains {
            $0[kSecAttrSynchronizable as String] as? Bool == true && $0[kSecAttrService as String] as? String == "de.superuser404.Carnelian.servers"
        })
    }

    @Test func aFailedRemovalIsSaid() async throws {
        let scene = try Scene()
        await scene.open()
        let settings = scene.settings()
        scene.base.app.breakKeychain()
        await settings.removeWarning().perform()
        #expect(settings.problem == .notRemoved)
        #expect(settings.server == scene.home)
        #expect(scene.model.phase.text == "ready home user-one")
    }

    @Test func renaming() async throws {
        let scene = try Scene()
        await scene.open()
        let settings = scene.settings()
        #expect(settings.name == "home")
        #expect(!settings.canRename)
        settings.name = "  "
        #expect(!settings.canRename)
        settings.name = " Cellar "
        #expect(settings.canRename)
        settings.rename()
        #expect(settings.name == "Cellar")
        #expect(!settings.canRename)
        #expect(scene.model.phase.text == "ready Cellar user-one")
        #expect(scene.model.servers.servers.map(\.address) == [scene.home.address])
    }

    /// The page can be older than the list.
    @Test func renamingKeepsAnAddressThatChangedMeanwhile() async throws {
        let scene = try Scene()
        await scene.open()
        let settings = scene.settings()
        let moved = ServerRecord(id: scene.home.id, name: "home", address: try ServerAddress(parsing: "new.local"))
        try scene.base.app.list.update(moved)
        settings.name = "Cellar"
        settings.rename()
        #expect(scene.model.servers.servers == [ServerRecord(id: moved.id, name: "Cellar", address: moved.address)])
    }

    @Test func aFailedRenameKeepsTheName() async throws {
        let scene = try Scene()
        await scene.open()
        let settings = scene.settings()
        settings.name = "Cellar"
        scene.base.app.keychain.fail { call, _ in call == .update ? errSecIO : nil }
        settings.rename()
        #expect(settings.problem == .notRenamed)
        #expect(settings.name == "Cellar")
        #expect(scene.model.servers.servers.map(\.name) == ["home"])
    }

    @Test func aFailedSignOutIsSaid() async throws {
        let scene = try Scene()
        await scene.open()
        scene.base.server.answer(deletion, 403)
        let settings = scene.settings()
        await settings.loadLogin()
        await settings.signOutWarning().perform()
        #expect(settings.problem == .signOut(.tokenNotDeleted(.forbidden)))
        #expect(settings.login == .signedIn(isOwnToken: true, expiresAt: own.expiresAt))

        let onlyHere = try #require(settings.signOutWarning().alternative)
        await onlyHere.perform()
        #expect(settings.problem == nil)
        #expect(settings.login == .signedOut)
    }

    /// The sign-out may finish during a lock, but the login cannot be read then.
    @Test func afterALockTheLoginIsReadAgain() async throws {
        let scene = try Scene()
        await scene.open()
        let gate = Gate()
        gate.close()
        scene.base.server.answer(deletion, 403)
        scene.base.server.hold(deletion, at: gate)
        let settings = scene.settings()
        let page = Task { await settings.followLogin() }
        await wait { settings.login != nil }
        let signOut = Task { await settings.signOutWarning().perform() }
        await gate.waitForArrival()
        scene.model.lock()
        gate.open()
        await signOut.value
        #expect(settings.login == .unreadable)

        await scene.model.unlock()
        await wait { settings.login == .signedIn(isOwnToken: true, expiresAt: own.expiresAt) }
        #expect(settings.signOutWarning().alternative != nil)
        page.cancel()
        await page.value
    }

    /// Without places to wrap, a long name gets a hyphen that is not part of it.
    @Test func questionsCanWrapAName() async throws {
        let long = try server("nb.example.com", at: "nb.example.com")
        let scene = try Scene(others: [long])
        await scene.open()
        for warning in [scene.settings(of: long).signOutWarning(), scene.settings(of: long).removeWarning()] {
            #expect(String(localized: warning.title).contains(long.name.withBreakPoints))
            #expect(String(localized: warning.consequence).contains(long.name.withBreakPoints))
        }
    }

    @Test func aNoteAboutAnOldTokenStaysUntilItIsRead() async throws {
        let scene = try Scene()
        await scene.open()
        #expect(!scene.settings().mayHaveOldToken)
        scene.model.noteOldToken(true, at: scene.home.address)
        #expect(scene.settings().mayHaveOldToken)
        #expect(ServerFlags(.oldToken, keychain: scene.base.app.keychain).isOn(for: scene.home.address))
        // Nothing but the address it belongs to.
        let note = try #require(scene.base.app.keychain.items.first { ($0[kSecAttrService as String] as? String)?.hasSuffix("old-tokens") == true })
        #expect(note[kSecValueData as String] as? Data == Data())
        #expect(note[kSecAttrAccount as String] as? String == scene.home.address.origin)
        scene.settings().confirmOldTokenNotice()
        #expect(!scene.settings().mayHaveOldToken)
        #expect(!ServerFlags(.oldToken, keychain: scene.base.app.keychain).isOn(for: scene.home.address))
    }

    @Test(arguments: [true, false]) func aNoteGoesWithItsServer(_ everywhere: Bool) async throws {
        let scene = try Scene()
        await scene.open()
        scene.model.noteOldToken(true, at: scene.home.address)
        try scene.model.remove(scene.home, everywhere: everywhere)
        #expect(!ServerFlags(.oldToken, keychain: scene.base.app.keychain).isOn(for: scene.home.address))
    }

    @Test func theReminderCanBeSetLater() async throws {
        let scene = try Scene()
        await scene.open()
        let settings = scene.settings()
        await settings.loadLogin()
        #expect(settings.reminder == .offered)
        await settings.remind()
        #expect(settings.reminder == .scheduled)
        #expect(scene.base.notifications.requests.count == 2)

        let later = scene.settings()
        await later.loadLogin()
        #expect(later.reminder == .scheduled)
    }

    @Test func withoutAnExpiryThereIsNoReminder() async throws {
        let scene = try Scene(login: secret)
        await scene.open()
        let settings = scene.settings()
        await settings.loadLogin()
        #expect(settings.reminder == .none)
    }
}

// MARK: Sync switch

@Suite(.timeLimit(.minutes(1)))
struct SyncRepairTests {
    @Test(arguments: [true, false]) func aDamagedSwitchIsWrittenAnew(_ isOn: Bool) throws {
        let app = try TestApp()
        app.setSyncSwitch("???")
        try app.arrives(try server("home"))
        app.model.reload()
        #expect(app.model.phase.text == "storageUnreadable")
        #expect(app.list.isSyncSwitchDamaged)

        try app.model.setSync(isOn)
        #expect(!app.list.isSyncSwitchDamaged)
        #expect(app.list.isSyncOn == isOn)
        #expect(app.model.phase.text == (isOn ? "locked" : "noServer"))
        #expect(app.keychain.items.contains { $0[kSecValueData as String] as? Data == Data((isOn ? "on" : "off").utf8) })
    }

    @Test func aRefusingKeychainLeavesItDamaged() throws {
        let app = try TestApp()
        app.setSyncSwitch("???")
        app.model.reload()
        app.keychain.fail { call, _ in call == .update ? errSecIO : nil }
        #expect(throws: ServerListError.self) { try app.model.setSync(true) }
        #expect(app.list.isSyncSwitchDamaged)
        #expect(app.model.phase.text == "storageUnreadable")
    }

    @Test func listedServersStayOpen() async throws {
        let home = try server("home")
        let app = try TestApp([home])
        app.setSyncSwitch("on")
        await app.model.unlock()
        try app.model.setSync(false)
        #expect(app.model.phase.text == "ready home user-one")
        #expect(app.list.servers == [home])
        try app.model.setSync(true)
        #expect(app.model.phase.text == "ready home user-one")
    }
}

// MARK: Replaced certificate

@Suite(.timeLimit(.minutes(1)))
struct ReplacedCertificateTests {
    private let old = Array(repeating: "AB", count: 32).joined(separator: ":")
    private let new = testCertificate.sha256

    private func scene() async throws -> Scene {
        let scene = try Scene()
        try scene.base.pins.confirm(old, for: scene.home.address)
        scene.base.server.show(old)
        await scene.open()
        return scene
    }

    @Test func bothFingerprintsShowAndNothingChanges() async throws {
        let scene = try await scene()
        scene.base.server.show(new)
        await scene.model.select(scene.home)
        #expect(scene.model.phase.text.hasPrefix("failed home certificateChanged"))

        let check = scene.settings().certificateCheck()
        #expect(check.state == .waiting)
        await check.look()
        #expect(check.state == .changed(confirmed: old, shown: new, isTrusted: false))
        #expect(try scene.base.pins.fingerprint(for: scene.home.address) == Fingerprint.normal(old))
        // The login went nowhere.
        #expect(scene.base.server.sent.last { $0.authorization != nil }?.pin.map(Fingerprint.display) == old)
    }

    @Test func acceptingItOpensTheServerAgain() async throws {
        let scene = try await scene()
        scene.base.server.show(new)
        await scene.model.select(scene.home)
        let check = scene.settings().certificateCheck()
        await check.look()
        await check.replace()
        #expect(check.state == .replaced(isTrusted: false))
        #expect(try scene.base.pins.fingerprint(for: scene.home.address) == Fingerprint.normal(new))
        #expect(scene.model.phase.text == "ready home user-one")
    }

    // MARK: One that iOS trusts

    @Test func aTrustedCertificateHasToBeConfirmedToo() async throws {
        let scene = try await scene()
        scene.base.server.show(new, isTrusted: true)
        await scene.model.select(scene.home)
        #expect(scene.model.phase.text.hasPrefix("failed home certificateChanged"))
        let check = scene.settings().certificateCheck()
        await check.look()
        #expect(check.state == .changed(confirmed: old, shown: new, isTrusted: true))
        #expect(try scene.base.pins.fingerprint(for: scene.home.address) == Fingerprint.normal(old))
        // The login went nowhere.
        #expect(scene.base.server.sent.last { $0.authorization != nil }?.pin.map(Fingerprint.display) == old)
    }

    /// Otherwise every renewal would ask, for Let's Encrypt every 60 days.
    @Test func confirmingATrustedOneRemovesThePin() async throws {
        let scene = try await scene()
        scene.base.server.show(new, isTrusted: true)
        let settings = scene.settings()
        #expect(settings.hasConfirmedCertificate)
        let check = settings.certificateCheck()
        await check.look()
        await check.replace()
        #expect(check.state == .replaced(isTrusted: true))
        #expect(try scene.base.pins.fingerprint(for: scene.home.address) == nil)
        #expect(scene.model.phase.text == "ready home user-one")
        // The row stays while the page behind it shows the result.
        #expect(settings.hasConfirmedCertificate)
        #expect(!scene.settings().hasConfirmedCertificate)

        scene.base.server.show(Array(repeating: "EF", count: 32).joined(separator: ":"), isTrusted: true)
        await scene.model.select(scene.home)
        #expect(scene.model.phase.text == "ready home user-one")
    }

    @Test func theSameCertificateNeedsNothing() async throws {
        let scene = try await scene()
        let check = scene.settings().certificateCheck()
        await check.look()
        #expect(check.state == .unchanged)
        await check.replace()
        #expect(try scene.base.pins.fingerprint(for: scene.home.address) == Fingerprint.normal(old))
    }

    @Test func aPinThatChangedMeanwhileIsNotReplaced() async throws {
        let scene = try await scene()
        scene.base.server.show(new)
        let check = scene.settings().certificateCheck()
        await check.look()
        let third = Array(repeating: "CD", count: 32).joined(separator: ":")
        try scene.base.pins.confirm(third, for: scene.home.address)
        await check.replace()
        #expect(check.state == .changed(confirmed: third, shown: new, isTrusted: false))
        #expect(try scene.base.pins.fingerprint(for: scene.home.address) == Fingerprint.normal(third))
    }

    @Test func whatCannotBeCheckedIsNotReplaced() async throws {
        let scene = try await scene()
        scene.base.server.fail("GET /api/instance", URLError(.timedOut))
        let check = scene.settings().certificateCheck()
        await check.look()
        #expect(check.state == .failed(.unreachable))
        scene.base.app.breakKeychain()
        await check.look()
        #expect(check.state == .storage)
    }

    @Test func aLockStopsTheLook() async throws {
        let scene = try await scene()
        let gate = Gate()
        gate.close()
        scene.base.server.hold("GET /api/instance", at: gate)
        scene.base.server.show(new)
        try scene.base.pins.confirm(new, for: scene.home.address)
        let check = scene.settings().certificateCheck()
        let look = Task { await check.look() }
        await gate.waitForArrival()
        scene.model.lock()
        #expect(check.state == .waiting)
        gate.open()
        await look.value
        #expect(check.state == .waiting)
        let before = scene.base.server.sent.count
        await check.look()
        #expect(check.state == .waiting)
        #expect(scene.base.server.sent.count == before)
    }

    @Test func aDamagedPinIsNotTriedAgain() async throws {
        let scene = try await scene()
        for item in scene.base.app.keychain.items where (item[kSecAttrService as String] as? String)?.hasSuffix("certificate-pins") == true {
            scene.base.app.keychain.replaceData(with: Data("no fingerprint".utf8), account: item[kSecAttrAccount as String] as? String)
        }
        let settings = scene.settings()
        #expect(settings.hasConfirmedCertificate)
        let check = settings.certificateCheck()
        await check.look()
        #expect(check.state == .damaged)
        // The way out the page names.
        try scene.model.remove(scene.home, everywhere: false)
        #expect(try scene.base.pins.fingerprint(for: scene.home.address) == nil)
    }

    /// Confirmed a moment ago and saved nowhere, so there is nothing to replace.
    @Test func aCertificateThatChangesInTheConnectFlowIsAWarning() async throws {
        let scene = try ConnectScene()
        scene.server.show(new)
        let model = scene.connect()
        await model.checkAddress()
        await model.confirmCertificate()
        #expect(model.step == .method(browserAvailable: false))

        scene.server.show(old)
        model.back()
        await model.checkAddress()
        #expect(model.step == .certificate(testCertificate, .justChanged(isTrusted: false)))
        #expect(CertificateWarningText(model.step).map { text($0.title) } == "The certificate has just changed")
        #expect(!model.isPinned)
        scene.server.show(new)
        await model.confirmCertificate()
        #expect(model.step == .method(browserAvailable: false))

        model.chooseToken()
        model.tokenText = "nbp_pasted"
        scene.server.show(old)
        await model.signInWithToken()
        #expect(model.step == .certificate(testCertificate, .justChanged(isTrusted: false)))
        #expect(CertificateWarningText(model.step).map { text($0.title) } == "The certificate has just changed")
        #expect(model.tokenText.isEmpty)
        #expect(!scene.server.sent.contains { $0.authorization != nil })
    }

    /// There are no settings for a server that is not in the list.
    @Test func aLoginWithoutAServerCanReplaceItInTheConnectFlow() async throws {
        let scene = try ConnectScene()
        scene.app.credentials.put(secret, for: scene.address)
        try scene.pins.confirm(old, for: scene.address)
        scene.server.show(new)
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .certificateChanged(confirmed: old, shown: new))
        #expect(model.listedServer == nil)

        let check = try #require(model.certificateCheck())
        await check.look()
        await check.replace()
        #expect(check.state == .replaced(isTrusted: false))
        model.back()
        await model.checkAddress()
        #expect(model.step == .method(browserAvailable: false))
    }

    @Test func aListedServerHasItInItsSettings() async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(servers: [home])
        try scene.pins.confirm(old, for: scene.address)
        scene.server.show(new)
        await scene.app.model.unlock()
        let model = scene.connect(to: home)
        await model.checkAddress()
        #expect(model.step == .certificateChanged(confirmed: old, shown: new))
        #expect(model.listedServer == home)
        #expect(model.certificateCheck() == nil)
    }
}
