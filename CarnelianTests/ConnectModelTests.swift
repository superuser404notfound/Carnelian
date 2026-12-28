import Foundation
import NetBirdKit
import Security
import Testing
@testable import Carnelian

private let otherFingerprint = Array(repeating: "AB", count: 32).joined(separator: ":")

// MARK: Address

@Suite(.timeLimit(.minutes(1)))
struct ConnectAddressTests {
    @Test(arguments: [("", AddressError.empty), ("http://nas.local", .notHTTPS), ("nas local", .invalid)])
    func aBadAddressContactsNobody(_ text: String, _ error: AddressError) async throws {
        let scene = try ConnectScene()
        let model = scene.connect()
        model.addressText = text
        await model.checkAddress()
        #expect(model.problem == .address(error))
        #expect(model.step == .address)
        #expect(scene.certificateLooks == 0)
        #expect(scene.server.sent.isEmpty)
    }

    @Test func withoutAPasscodeNothingStarts() async throws {
        let scene = try ConnectScene()
        scene.hasPasscode = false
        let model = scene.connect()
        #expect(model.problem == .noPasscode)
        await model.checkAddress()
        #expect(model.problem == .noPasscode)
        #expect(scene.certificateLooks == 0)

        scene.hasPasscode = true
        model.checkPasscode()
        #expect(model.problem == nil)
        await model.checkAddress()
        #expect(model.step == .method(browserAvailable: false))
    }

    @Test func unfinishedServerPointsToTheWeb() async throws {
        let scene = try ConnectScene()
        scene.server.answer("GET /api/instance", 200, #"{"setup_required":true}"#)
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .address)
        #expect(model.problem == .setupRequired)
    }

    @Test(arguments: [401, 404, 405]) func anOlderServerWithoutThatAnswerIsFine(_ status: Int) async throws {
        let scene = try ConnectScene()
        scene.server.answer("GET /api/instance", status)
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .method(browserAvailable: false))
    }

    @Test func anotherServiceIsNotNetBird() async throws {
        let scene = try ConnectScene()
        scene.server.answer("GET /api/instance", 200, "<html>")
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .address)
        #expect(model.problem == .api(.unexpectedResponse))
    }

    @Test func browserOnlyWithBuiltInLogin() async throws {
        let scene = try ConnectScene()
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .method(browserAvailable: false))

        scene.server.offerBrowserLogin(at: scene.address.origin)
        model.back()
        await model.checkAddress()
        #expect(model.step == .method(browserAvailable: true))
    }

    /// Nothing that looks for the login page may pass a broken connection off as "no login page".
    @Test func aLostConnectionIsNotAMissingLoginPage() async throws {
        let scene = try ConnectScene()
        scene.server.fail("GET /oauth2/.well-known/openid-configuration", URLError(.timedOut))
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .address)
        #expect(model.problem == .api(.unreachable))
    }

    @Test func aListedServerWithALoginStaysAsItIs() async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(servers: [home])
        await scene.app.model.unlock()
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.problem == .alreadyListed(home))
        #expect(model.step == .address)
        #expect(scene.certificateLooks == 0)
        #expect(scene.app.list.servers == [home])
    }

    @Test func aListedServerWithoutALoginGetsOne() async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(signedOut: [home])
        await scene.app.model.unlock()
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_typed"
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(scene.saved?.secret == "nbp_typed")
        #expect(scene.app.list.servers == [home])
        #expect(scene.app.model.phase.text == "ready home user-one")
    }

    @Test func aKnownServerIsNotContactedBeforeTheTap() async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(signedOut: [home])
        await scene.app.model.unlock()
        let model = scene.connect(to: home)
        #expect(model.addressText == "https://nas.local")
        #expect(model.step == .address)
        try await Task.sleep(for: .milliseconds(50))
        #expect(scene.certificateLooks == 0)
        #expect(scene.server.sent.isEmpty)
        await model.checkAddress()
        #expect(model.step == .method(browserAvailable: false))
    }

    @Test func answersAfterLeavingAreIgnored() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        scene.certificateGate.close()
        let model = scene.connect()
        let check = Task { await model.checkAddress() }
        await scene.certificateGate.waitForArrival()
        #expect(model.isWorking)
        model.leave()
        scene.certificateGate.open()
        await check.value
        #expect(model.step == .address)
        #expect(model.problem == nil)
    }
}

// MARK: Certificate

@Suite(.timeLimit(.minutes(1)))
struct ConnectCertificateTests {
    @Test func unknownCertificateIsShownFirst() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .certificate(testCertificate))
        #expect(scene.server.sent.isEmpty)
        #expect(try scene.pins.fingerprint(for: scene.address) == nil)

        await model.confirmCertificate()
        #expect(model.step == .method(browserAvailable: false))
        #expect(scene.server.sent.allSatisfy { $0.authorization == nil && $0.pin != nil })
        #expect(try scene.pins.fingerprint(for: scene.address).map(Fingerprint.display) == testCertificate.sha256)
    }

    @Test(arguments: ["nb.example.com", "100.92.14.3"])
    func whereIOSBlocksItThereIsOnlyHelp(_ address: String) async throws {
        let scene = try ConnectScene(address)
        scene.server.show(testCertificate.sha256)
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .certificateHelp)
        await model.confirmCertificate()
        #expect(model.step == .certificateHelp)
        #expect(try scene.pins.fingerprint(for: scene.address) == nil)
        #expect(scene.server.sent.isEmpty)
    }

    @Test func anotherCertificateThanThePinnedOneIsAWarning() async throws {
        let scene = try ConnectScene()
        try scene.pins.confirm(otherFingerprint, for: scene.address)
        scene.server.show(testCertificate.sha256)
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .certificateChanged(confirmed: otherFingerprint, shown: testCertificate.sha256))
        await model.confirmCertificate()
        #expect(try scene.pins.fingerprint(for: scene.address).map(Fingerprint.display) == otherFingerprint)
        #expect(scene.server.sent.isEmpty)
        model.leave()
        #expect(try scene.pins.fingerprint(for: scene.address) != nil)
    }

    /// Another window may have confirmed one while this screen was open.
    @Test func confirmingNeverReplacesAPin() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        let model = scene.connect()
        await model.checkAddress()
        try scene.pins.confirm(otherFingerprint, for: scene.address)
        await model.confirmCertificate()
        #expect(model.step == .certificateChanged(confirmed: otherFingerprint, shown: testCertificate.sha256))
        #expect(try scene.pins.fingerprint(for: scene.address).map(Fingerprint.display) == otherFingerprint)
    }

    @Test func anUnreadablePinIsNotAFirstVisit() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        scene.app.breakKeychain()
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.problem == .storage)
        #expect(model.step == .address)
    }

    @Test func leavingRemovesThePin() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        let model = scene.connect()
        await model.checkAddress()
        await model.confirmCertificate()
        model.leave()
        #expect(try scene.pins.fingerprint(for: scene.address) == nil)
    }

    @Test func anotherAddressRemovesThePinOfTheFirst() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        let model = scene.connect()
        await model.checkAddress()
        await model.confirmCertificate()
        model.back()
        #expect(model.step == .address)
        model.addressText = "other.local"
        await model.checkAddress()
        #expect(try scene.pins.fingerprint(for: scene.address) == nil)
    }

    @Test func leavingKeepsThePinOfAListedServer() async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(signedOut: [home])
        await scene.app.model.unlock()
        scene.server.show(testCertificate.sha256)
        let model = scene.connect(to: home)
        await model.checkAddress()
        await model.confirmCertificate()
        model.leave()
        #expect(try scene.pins.fingerprint(for: scene.address) != nil)
    }
}

// MARK: Access token

@Suite(.timeLimit(.minutes(1)))
struct ConnectTokenTests {
    private static let tokens = """
        [{"id":"never","name":"never used","expiration_date":"2027-06-01T00:00:00Z"},
         {"id":"old","name":"old","last_used":"2026-01-01T00:00:00Z","expiration_date":"2027-02-01T00:00:00Z"},
         {"id":"new","name":"new","last_used":"2026-12-27T00:00:00.5Z","expiration_date":"2027-01-26T20:14:34.940907875Z"}]
        """

    @Test func nothingIsSavedBeforeTheServerAccepted() async throws {
        let scene = try ConnectScene()
        scene.server.answer("GET /api/users/current", 401)
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_wrong"
        await model.signInWithToken()
        #expect(model.problem == .api(.unauthorized))
        #expect(model.step == .token)
        #expect(scene.app.credentials.saveCount == 0)
        #expect(scene.saved == nil)
        #expect(scene.app.list.servers.isEmpty)
    }

    @Test func aPastedTokenIsTrimmedAndSaved() async throws {
        let scene = try ConnectScene()
        let model = await scene.connectToTokenStep()
        model.tokenText = "  nbp_pasted\n"
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(scene.server.sent.last?.authorization == "Token nbp_pasted")
        #expect(scene.saved == StoredLogin(secret: "nbp_pasted", tokenID: nil, expiresAt: nil))
        #expect(scene.app.list.servers.map(\.address) == [scene.address])
        #expect(model.tokenText.isEmpty)
        // Unknown expiry, nothing to remind of.
        #expect(model.reminder == .none)
        #expect(scene.app.credentials.loads.count > 0)
    }

    @Test func afterSigningInTheNewServerIsTheOpenOne() async throws {
        let work = try server("work")
        let scene = try ConnectScene(servers: [work])
        await scene.app.model.unlock()
        #expect(scene.app.model.phase.text == "ready work user-one")
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(scene.app.model.phase.text == "ready nas.local user-one")
        #expect(scene.app.list.servers.count == 2)
    }

    @Test func theFirstServerOpensAfterTheUnlock() async throws {
        let scene = try ConnectScene()
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(scene.app.model.phase.text == "locked")
        await scene.app.model.unlock()
        #expect(scene.app.model.phase.text == "ready nas.local user-one")
    }

    @Test(arguments: ["", "  ", "two words", "nbp_ü", "a\r\nX-Header: b"])
    func whatIsNoTokenIsNotSent(_ text: String) async throws {
        let scene = try ConnectScene()
        let model = await scene.connectToTokenStep()
        let before = scene.server.sent.count
        model.tokenText = text
        await model.signInWithToken()
        #expect(model.problem == .notAToken)
        #expect(scene.server.sent.count == before)
    }

    @Test func mostRecentTokenIsSuggested() async throws {
        let scene = try ConnectScene()
        scene.server.answer("GET /api/users/user-one/tokens", 200, Self.tokens)
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        guard case .expiry(let tokens) = model.step else {
            Issue.record("No question about the expiry")
            return
        }
        #expect(tokens.map(\.id) == ["new", "old", "never"])
        #expect(scene.saved == nil)

        await model.finish(choosing: tokens[0])
        #expect(model.step == .done)
        let saved = try #require(scene.saved)
        #expect(saved.tokenID == nil)
        let expiry = try #require(saved.expiresAt)
        #expect(abs(expiry.timeIntervalSince(try Date("2027-01-26T20:14:34Z", strategy: .iso8601))) < 1)
        #expect(model.expiresAt == expiry)
    }

    @Test func theExpiryQuestionCanBeSkipped() async throws {
        let scene = try ConnectScene()
        scene.server.answer("GET /api/users/user-one/tokens", 200, Self.tokens)
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        await model.finish(choosing: nil)
        #expect(model.step == .done)
        #expect(scene.saved == StoredLogin(secret: "nbp_pasted", tokenID: nil, expiresAt: nil))
    }

    @Test func leavingTheStepDropsTheToken() async throws {
        let scene = try ConnectScene()
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_typed"
        model.back()
        #expect(model.step == .method(browserAvailable: false))
        #expect(model.tokenText.isEmpty)
    }

    @Test func aLockDropsTheTypedToken() async throws {
        let home = try server("home")
        let scene = try ConnectScene(servers: [home])
        await scene.app.model.unlock()
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_typed"
        scene.app.goAway(for: .seconds(59))
        #expect(model.tokenText == "nbp_typed")
        scene.app.goAway(for: .seconds(61))
        #expect(model.tokenText.isEmpty)
        #expect(model.step == .token)
    }

    /// There is no lock screen without a server, but the time still counts.
    @Test func theFirstTokenIsDroppedLikeAnyOther() async throws {
        let scene = try ConnectScene()
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_typed"
        scene.app.goAway(for: .seconds(59))
        #expect(model.tokenText == "nbp_typed")
        scene.app.goAway(for: .seconds(61))
        #expect(model.tokenText.isEmpty)
    }

    @Test func aLockDropsAnAcceptedTokenThatIsNotSaved() async throws {
        let scene = try ConnectScene()
        scene.server.answer("GET /api/users/user-one/tokens", 200, Self.tokens)
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        scene.app.goAway(for: .seconds(61))
        #expect(model.step == .token)
        await model.finish(choosing: nil)
        #expect(scene.saved == nil)
        #expect(scene.app.list.servers.isEmpty)
    }

    @Test func whenTheServerCannotBeSavedTheLoginGoesToo() async throws {
        let scene = try ConnectScene()
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_pasted"
        scene.breakServerList()
        await model.signInWithToken()
        #expect(model.problem == .notSaved(leftover: nil))
        #expect(model.step == .token)
        #expect(scene.app.credentials.saveCount == 1)
        #expect(scene.saved == nil)
        #expect(scene.app.list.servers.isEmpty)
        #expect(!scene.server.lines.contains { $0.hasPrefix("DELETE") })
    }

    /// Left from an installation before, or from an interrupted removal.
    @Test func aLoginFromBeforeIsNotRemoved() async throws {
        let scene = try ConnectScene()
        scene.app.credentials.put(secret, for: scene.address)
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_pasted"
        scene.breakServerList()
        await model.signInWithToken()
        #expect(model.problem == .notSaved(leftover: nil))
        #expect(scene.saved?.secret == "nbp_pasted")
    }

    @Test func anEarlierLoginIsReplacedOnlyByAnAcceptedOne() async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(servers: [home])
        await scene.app.model.unlock()
        scene.server.answer("GET /api/users/current", 401)
        let model = scene.connect(to: home)
        await model.checkAddress()
        model.chooseToken()
        model.tokenText = "nbp_new"
        await model.signInWithToken()
        #expect(scene.saved == secret)

        scene.server.answer("GET /api/users/current", 200, userOne)
        model.tokenText = "nbp_new"
        await model.signInWithToken()
        #expect(scene.saved?.secret == "nbp_new")
        #expect(scene.app.list.servers == [home])
    }

    @Test func aRefusingKeychainSavesNoServer() async throws {
        let scene = try ConnectScene()
        scene.app.credentials.failSaves(.failed(errSecIO))
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(model.problem == .notSaved(leftover: nil))
        #expect(scene.app.list.servers.isEmpty)
    }

    @Test func aSavedServerKeepsItsPin() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        let model = scene.connect()
        await model.checkAddress()
        await model.confirmCertificate()
        model.chooseToken()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        model.leave()
        #expect(try scene.pins.fingerprint(for: scene.address) != nil)
    }
}

extension ConnectScene {
    func breakServerList() {
        app.keychain.fail { call, query in
            call == .add && query[kSecAttrService as String] as? String == "de.superuser404.Carnelian.servers" ? errSecIO : nil
        }
    }
}
