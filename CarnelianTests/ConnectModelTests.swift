import Foundation
import NetBirdKit
import Observation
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
        // Only together with the login.
        #expect(try scene.pins.fingerprint(for: scene.address) == nil)

        model.chooseToken()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(try scene.pins.fingerprint(for: scene.address).map(Fingerprint.display) == testCertificate.sha256)
    }

    @Test(arguments: ["nb.example.com", "100.92.14.3"])
    func whereIOSBlocksItThereIsOnlyHelp(_ address: String) async throws {
        let scene = try ConnectScene(address)
        scene.server.show(testCertificate.sha256)
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .certificateHelp())
        await model.confirmCertificate()
        #expect(model.step == .certificateHelp())
        #expect(try scene.pins.fingerprint(for: scene.address) == nil)
        #expect(scene.server.sent.isEmpty)
    }

    // MARK: Trusted until now

    /// A login without a pin means that iOS trusted the server when it was made.
    @Test(arguments: [true, false]) func aServerThatWasTrustedIsNotAFirstVisit(_ isReadable: Bool) async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(servers: [home])
        await scene.app.model.unlock()
        if !isReadable { scene.app.credentials.fail(.failed(errSecIO)) }
        scene.server.show(testCertificate.sha256)
        let model = scene.connect(to: home)
        await model.checkAddress()
        #expect(model.step == .certificate(testCertificate, .noLongerTrusted))
        #expect(CertificateWarningText(model.step).map { text($0.title) } == "This device no longer trusts this server")
        #expect(scene.server.sent.isEmpty)

        await model.confirmCertificate()
        #expect(model.step == .method(browserAvailable: false))
        #expect(CertificateWarningText(model.step) == nil)
    }

    @Test func helpToInstallACertificateWarnsTooIfItWasTrusted() async throws {
        let home = try server("home", at: "nb.example.com")
        let scene = try ConnectScene("nb.example.com", servers: [home])
        await scene.app.model.unlock()
        scene.server.show(testCertificate.sha256)
        let model = scene.connect(to: home)
        await model.checkAddress()
        #expect(model.step == .certificateHelp(wasTrusted: true))
        #expect(CertificateWarningText(model.step) != nil)
    }

    @Test func withoutALoginHereItIsAFirstVisit() async throws {
        let (scene, home) = try await listed()
        let model = scene.connect(to: home)
        await model.checkAddress()
        #expect(model.step == .certificate(testCertificate, .firstVisit))
        #expect(CertificateWarningText(model.step) == nil)
    }

    // MARK: Moved on another device

    @Test func signingInAtANewAddressWarnsUntilItWorked() async throws {
        let home = try server("home", at: "old.local")
        let scene = try ConnectScene(servers: [home])
        await scene.app.model.unlock()
        let moved = ServerRecord(id: home.id, name: "home", address: scene.address)
        for item in scene.app.keychain.items where item[kSecAttrAccount as String] as? String == home.id.uuidString {
            scene.app.keychain.replaceData(with: try JSONEncoder().encode(moved), account: item[kSecAttrAccount as String] as? String)
        }
        try scene.app.list.reload()
        let model = scene.connect(to: moved)
        #expect(model.earlierAddress == home.address)
        let warning = text(MovedServerText(old: home.address, new: moved.address).advice)
        #expect(warning.contains("old.local") && warning.contains("nas.local"))

        await model.checkAddress()
        #expect(model.earlierAddress == home.address)
        model.chooseToken()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(model.earlierAddress == nil)
        #expect(scene.app.list.earlierAddress(of: moved) == nil)
    }

    // MARK: A real certificate in place of the confirmed one

    @Test func aTrustedCertificateDoesNotPassThePin() async throws {
        let (scene, home) = try await listed()
        try scene.pins.confirm(otherFingerprint, for: scene.address)
        scene.server.show(testCertificate.sha256, isTrusted: true)
        let model = scene.connect(to: home)
        await model.checkAddress()
        #expect(model.step == .certificateChanged(confirmed: otherFingerprint, shown: testCertificate.sha256))
        // Only the question whether iOS trusts it may go out, and never with a login.
        #expect(scene.server.sent.allSatisfy { $0.authorization == nil })
    }

    // MARK: Token only next to a confirmed certificate

    /// The browser does not know the fingerprint. The user would have to click its warning away and could then type the
    /// password for somebody else.
    private func expectTokenOnly(_ model: ConnectModel, _ scene: ConnectScene) async {
        #expect(model.step == .method(browserAvailable: false))
        #expect(model.isPinned)
        model.chooseBrowser()
        #expect(model.step == .method(browserAvailable: false))
        await model.signInWithBrowser()
        #expect(scene.sheet.opened.isEmpty)
        model.chooseToken()
        #expect(model.step == .token)
    }

    @Test func theFirstSignInAfterConfirmingIsWithAToken() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        scene.server.offerBrowserLogin(at: scene.address.origin)
        let model = scene.connect()
        await model.checkAddress()
        await model.confirmCertificate()
        await expectTokenOnly(model, scene)
    }

    /// Without a login here, and with one that the server does not take any more.
    @Test(arguments: [false, true]) func signingInAgainIsWithATokenToo(_ hasLogin: Bool) async throws {
        let (scene, home) = try await listed()
        try scene.pins.confirm(testCertificate.sha256, for: scene.address)
        if hasLogin { scene.app.credentials.put(secret, for: scene.address) }
        scene.server.offerBrowserLogin(at: scene.address.origin)
        let model = scene.connect(to: home)
        await model.checkAddress()
        await expectTokenOnly(model, scene)
    }

    @Test func aServerFromAnotherDeviceIsSignedInWithATokenToo() async throws {
        let scene = try ConnectScene()
        let home = try server("home", at: "nas.local")
        try scene.app.arrives(home)
        scene.app.model.reload()
        await scene.app.model.unlock()
        scene.server.show(testCertificate.sha256)
        scene.server.offerBrowserLogin(at: scene.address.origin)
        let model = scene.connect(to: home)
        await model.checkAddress()
        #expect(model.step == .certificate(testCertificate))
        await model.confirmCertificate()
        await expectTokenOnly(model, scene)
    }

    /// Another window confirmed one while this one was at the button that opens the login page.
    @Test func aPinThatComesLateStopsTheBrowserToo() async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(signedOut: [home])
        await scene.app.model.unlock()
        let model = await scene.connectToBrowserStep(to: home)
        try scene.pins.confirm(trustedCertificate, for: scene.address)
        await model.signInWithBrowser()
        await expectTokenOnly(model, scene)
    }

    @Test(arguments: [true, false]) func aPinThatCannotBeReadStopsTheBrowser(_ isDamaged: Bool) async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(signedOut: [home])
        await scene.app.model.unlock()
        let model = await scene.connectToBrowserStep(to: home)
        try scene.pins.confirm(trustedCertificate, for: scene.address)
        if isDamaged {
            for item in scene.app.keychain.items where (item[kSecAttrService as String] as? String)?.hasSuffix("certificate-pins") == true {
                scene.app.keychain.replaceData(with: Data("no fingerprint".utf8), account: item[kSecAttrAccount as String] as? String)
            }
        } else {
            scene.app.keychain.fail { call, query in
                (query[kSecAttrService as String] as? String)?.hasSuffix("certificate-pins") == true ? errSecInteractionNotAllowed : nil
            }
        }
        await model.signInWithBrowser()
        #expect(scene.sheet.opened.isEmpty)
        #expect(model.problem == (isDamaged ? .certificateDamaged : .storage))
    }

    /// The dashboard in the browser of this device would show the same warning.
    @Test func theTokenHelpDoesNotLeadToTheWarningEither() {
        let (usual, pinned) = (TokenHelpView.steps(isPinned: false).map(text), TokenHelpView.steps(isPinned: true).map(text))
        #expect(usual[0] == "Open the NetBird dashboard in a browser and sign in.")
        #expect(pinned[0].contains("On a device that already trusts the server’s certificate"))
        #expect(pinned[3].contains("bring it to this device"))
        // No token is made for them, so nothing else says how long is usual.
        #expect(pinned[2].contains("for example 90"))
    }

    // MARK: Another certificate

    /// The same unexpected certificate, seen again after a step back. It must not pass for a first visit.
    @Test(arguments: [false, true]) func aChangeIsNotForgottenAfterAStepBack(_ isTrusted: Bool) async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        let model = scene.connect()
        await model.checkAddress()
        await model.confirmCertificate()
        model.back()
        scene.server.show(otherFingerprint, isTrusted: isTrusted)
        let warning = ConnectModel.Step.certificate(testCertificate, .justChanged(isTrusted: isTrusted))
        for address in ["nas.local", "nas.local", "other.local", "nas.local"] {
            model.addressText = address
            await model.checkAddress()
            if address == "nas.local" { #expect(model.step == warning) }
            model.back()
        }
    }

    /// B6: a pin for another certificate never gets as far as the browser, and once it is gone there is no notice.
    @Test func theBrowserNoticeGoesWithThePin() async throws {
        let (scene, home) = try await listed()
        try scene.pins.confirm(otherFingerprint, for: scene.address)
        scene.server.show(testCertificate.sha256, isTrusted: true)
        scene.server.offerBrowserLogin(at: scene.address.origin)
        let check = CertificateCheck(app: scene.app.model, tools: scene.tools, address: scene.address)
        await check.look()
        await check.replace()
        #expect(try pin(scene) == nil)
        let model = scene.connect(to: home)
        await model.checkAddress()
        #expect(model.step == .method(browserAvailable: true))
        #expect(!model.isPinned)
    }

    @Test func aPastedTokenOffersToClearTheClipboard() async throws {
        let scene = try ConnectScene()
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_pasted"
        #expect(model.clipboard == .untouched)
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(model.clipboard == .mayHaveToken)
        #expect(scene.clipboardClears == 0)
        model.clearClipboard()
        #expect(model.clipboard == .cleared)
        #expect(scene.clipboardClears == 1)
        model.clearClipboard()
        #expect(scene.clipboardClears == 1)
    }

    /// Nobody pasted anything then.
    @Test func aBrowserLoginSaysNothingAboutTheClipboard() async throws {
        let scene = try ConnectScene()
        scene.server.offerBrowserLogin(at: scene.address.origin)
        let model = await scene.connectToBrowserStep()
        await model.signInWithBrowser()
        #expect(model.step == .done)
        #expect(model.clipboard == .untouched)
    }

    /// Confirmed a moment ago, then replaced by one that iOS trusts. A pin for that one would ask again at each renewal.
    @Test func aTrustedReplacementInTheFlowIsNotPinned() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        scene.server.offerBrowserLogin(at: scene.address.origin)
        let model = scene.connect()
        await model.checkAddress()
        await model.confirmCertificate()
        #expect(model.isPinned)
        model.back()
        scene.server.show(otherFingerprint, isTrusted: true)
        await model.checkAddress()
        #expect(model.step == .certificate(testCertificate, .justChanged(isTrusted: true)))
        await model.confirmCertificate()
        #expect(model.step == .method(browserAvailable: true))
        #expect(!model.isPinned)
        model.chooseToken()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(try pin(scene) == nil)
    }

    @Test func aDamagedPinIsNamed() async throws {
        let (scene, home) = try await listed()
        try scene.pins.confirm(otherFingerprint, for: scene.address)
        for item in scene.app.keychain.items where (item[kSecAttrService as String] as? String)?.hasSuffix("certificate-pins") == true {
            scene.app.keychain.replaceData(with: Data("no fingerprint".utf8), account: item[kSecAttrAccount as String] as? String)
        }
        let model = scene.connect(to: home)
        await model.checkAddress()
        #expect(model.step == .address)
        #expect(model.problem == .certificateDamaged)
        #expect(text(ConnectProblemText(.certificateDamaged, place: .browser(.you, isElsewhere: false)).title) == "Stored certificate damaged")
    }

    private func listed() async throws -> (ConnectScene, ServerRecord) {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(signedOut: [home])
        await scene.app.model.unlock()
        scene.server.show(testCertificate.sha256)
        return (scene, home)
    }

    private func pin(_ scene: ConnectScene) throws -> String? { try scene.pins.fingerprint(for: scene.address).map(Fingerprint.display) }

    @Test func anotherCertificateThanThePinnedOneIsAWarning() async throws {
        let (scene, home) = try await listed()
        try scene.pins.confirm(otherFingerprint, for: scene.address)
        for model in [scene.connect(to: home), scene.connect()] {
            await model.checkAddress()
            #expect(model.step == .certificateChanged(confirmed: otherFingerprint, shown: testCertificate.sha256))
            await model.confirmCertificate()
            #expect(model.step == .certificateChanged(confirmed: otherFingerprint, shown: testCertificate.sha256))
            model.leave()
        }
        #expect(scene.server.sent.isEmpty)
        #expect(try pin(scene) == otherFingerprint)
    }

    /// For an address with a login the pin counts too, the list may be behind.
    @Test func aPinWithALoginCounts() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        scene.app.credentials.put(secret, for: scene.address)
        try scene.pins.confirm(otherFingerprint, for: scene.address)
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .certificateChanged(confirmed: otherFingerprint, shown: testCertificate.sha256))
    }

    /// iOS ended the app in the middle, or the keychain outlived the app. Nobody uses that pin.
    @Test func aPinWithoutServerAndLoginMeansNothing() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        try scene.pins.confirm(otherFingerprint, for: scene.address)
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.step == .certificate(testCertificate))
        #expect(scene.server.sent.isEmpty)
        await model.confirmCertificate()
        #expect(model.step == .method(browserAvailable: false))
        #expect(model.isPinned)
        model.chooseToken()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(try pin(scene) == testCertificate.sha256)
    }

    @Test func aPinThatMeansNothingGoesWhenTheSystemTrustsTheServer() async throws {
        let scene = try ConnectScene()
        try scene.pins.confirm(otherFingerprint, for: scene.address)
        let model = await scene.connectToTokenStep()
        #expect(!model.isPinned)
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(try pin(scene) == nil)
    }

    /// Another window may have saved the server while this screen was open.
    @Test func confirmingNeverReplacesAPinThatCounts() async throws {
        let (scene, home) = try await listed()
        let model = scene.connect(to: home)
        await model.checkAddress()
        #expect(model.step == .certificate(testCertificate))
        try scene.pins.confirm(otherFingerprint, for: scene.address)
        await model.confirmCertificate()
        #expect(model.step == .certificateChanged(confirmed: otherFingerprint, shown: testCertificate.sha256))
        #expect(try pin(scene) == otherFingerprint)
    }

    @Test func savingNeverReplacesAPinThatCounts() async throws {
        let (scene, home) = try await listed()
        let model = scene.connect(to: home)
        await model.checkAddress()
        await model.confirmCertificate()
        model.chooseToken()
        model.tokenText = "nbp_pasted"
        let gate = Gate()
        gate.close()
        scene.server.hold("GET /api/users/user-one/tokens", at: gate)
        let login = Task { await model.signInWithToken() }
        await gate.waitForArrival()
        try scene.pins.confirm(otherFingerprint, for: scene.address)
        gate.open()
        await login.value
        #expect(model.problem == .notSaved(leftover: nil))
        #expect(try pin(scene) == otherFingerprint)
        #expect(scene.saved == nil)
    }

    @Test(arguments: ["certificate-pins", "servers"]) func whatCannotBeReadIsNotAFirstVisit(_ service: String) async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        let unreadable = { (scene: ConnectScene) in
            scene.app.keychain.fail { call, query in
                let isRead = call == .read || call == .readAll
                return isRead && query[kSecAttrService as String] as? String == "de.superuser404.Carnelian.\(service)" ? errSecInteractionNotAllowed : nil
            }
        }
        unreadable(scene)
        let model = scene.connect()
        await model.checkAddress()
        #expect(model.problem == .storage)
        #expect(model.step == .address)

        scene.app.keychain.work()
        await model.checkAddress()
        #expect(model.step == .certificate(testCertificate))
        unreadable(scene)
        await model.confirmCertificate()
        #expect(model.problem == .storage)
        #expect(model.step == .certificate(testCertificate))
        #expect(!model.isPinned)
    }

    @Test func leavingTheFlowWritesNothing() async throws {
        for (scene, home) in [(try ConnectScene(), nil), try await listed()] as [(ConnectScene, ServerRecord?)] {
            scene.server.show(testCertificate.sha256)
            let model = scene.connect(to: home)
            await model.checkAddress()
            await model.confirmCertificate()
            #expect(model.step == .method(browserAvailable: false))
            // Not even for a moment, iOS may end the app at any time.
            #expect(try pin(scene) == nil)
            model.leave()
            #expect(try pin(scene) == nil)
            #expect(scene.app.credentials.saveCount == 0)
        }
    }

    @Test func aConfirmationBelongsToOneAddress() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        let model = scene.connect()
        await model.checkAddress()
        await model.confirmCertificate()
        model.back()
        model.addressText = "other.local"
        await model.checkAddress()
        #expect(model.step == .certificate(testCertificate))
    }

    @Test func aLoginThatCannotBeSavedLeavesNoPin() async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        scene.app.credentials.failSaves(.failed(errSecIO))
        let model = scene.connect()
        await model.checkAddress()
        await model.confirmCertificate()
        model.chooseToken()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(model.problem == .notSaved(leftover: nil))
        #expect(try pin(scene) == nil)
    }

    /// The tap and the lock, the swipe or "Back" can come in the same moment.
    @Test(arguments: [true, false]) func aConfirmationStoppedBeforeItStartedDoesNothing(_ isLeaving: Bool) async throws {
        let scene = try ConnectScene()
        scene.server.show(testCertificate.sha256)
        let model = scene.connect()
        await model.checkAddress()
        let looks = scene.certificateLooks
        let tap = Task { await model.confirmCertificate() }
        // The main actor takes them in this order: the tap, which only queues its work, then this, then the work.
        let stop = Task {
            #expect(model.isWorking)
            if isLeaving { model.leave() } else { model.back() }
        }
        await stop.value
        await tap.value
        #expect(!model.isPinned)
        #expect(scene.certificateLooks == looks)
        guard !isLeaving else { return }
        // Nothing was confirmed, so the same certificate is asked about again.
        await model.checkAddress()
        #expect(!model.isPinned)
        #expect(model.step == .certificate(testCertificate, .firstVisit))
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

    /// NetBird 0.86.0 answers so for a service user, whatever its role.
    @Test func theTokenOfAServiceUserIsNamed() async throws {
        let scene = try ConnectScene()
        let model = await scene.connectToTokenStep()
        scene.server.answer("GET /api/users/current", 403, #"{"message":"permission denied"}"#)
        model.tokenText = "nbp_service"
        await model.signInWithToken()
        #expect(model.problem == .serviceUserToken)
        #expect(model.step == .token)
        #expect(scene.saved == nil)
        let advice = try #require(ConnectProblemText(.serviceUserToken, place: .browser(.you, isElsewhere: false)).advice)
        #expect(text(advice).contains("service user") && text(advice).contains("normal user"))
    }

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
        #expect(model.problem == .notListed)
        #expect(scene.saved?.secret == "nbp_pasted")

        scene.app.keychain.work()
        let before = scene.server.sent.count
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(scene.app.list.servers.map(\.address) == [scene.address])
        #expect(!scene.server.lines.dropFirst(before).contains("GET /api/users/user-one/tokens"))
    }

    @Test func aChoiceStoppedBeforeItStartedSavesNothing() async throws {
        let scene = try ConnectScene()
        scene.server.answer("GET /api/users/user-one/tokens", 200, Self.tokens)
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        // Queued the moment the work is announced, so it always runs before the work itself.
        withObservationTracking { _ = model.isWorking } onChange: { Task { @MainActor in model.leave() } }
        await model.finish(choosing: nil)
        #expect(scene.app.credentials.saveCount == 0)
        #expect(scene.app.list.servers.isEmpty)
    }

    // MARK: The server the user came from

    @Test func aRemovedServerIsNotBroughtBack() async throws {
        let home = try server("home", at: "nas.local")
        for known in [home, nil] {
            let scene = try ConnectScene(signedOut: [home])
            await scene.app.model.unlock()
            let model = await scene.connectToTokenStep(to: known)
            try scene.app.list.remove(home, everywhere: true)
            model.tokenText = "nbp_pasted"
            await model.signInWithToken()
            #expect(model.problem == .serverGone(leftover: nil))
            #expect(model.step == .address)
            #expect(scene.app.credentials.saveCount == 0)
            #expect(scene.app.list.servers.isEmpty)
        }
    }

    @Test func aMovedServerGetsNoLoginForItsOldAddress() async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(signedOut: [home])
        await scene.app.model.unlock()
        let model = await scene.connectToTokenStep(to: home)
        let moved = ServerRecord(id: home.id, name: "home", address: try ServerAddress(parsing: "new.local"))
        try scene.app.list.update(moved)
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(model.problem == .serverGone(leftover: nil))
        #expect(scene.app.credentials.saveCount == 0)
        #expect(scene.app.list.servers == [moved])
        // And nothing more is sent to the address it had.
        let before = scene.certificateLooks
        await model.checkAddress()
        #expect(model.problem == .serverGone(leftover: nil))
        #expect(scene.certificateLooks == before)
    }

    @Test func aServerMergedWithItsTwinIsStillTheSame() async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(signedOut: [home])
        await scene.app.model.unlock()
        let model = await scene.connectToTokenStep(to: home)
        let twin = try scene.app.twinArrives(of: home)
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(scene.app.list.servers == [twin])
    }

    @Test func aServerHiddenHereComesBackWithItsName() async throws {
        let home = try server("home", at: "nas.local")
        let scene = try ConnectScene(signedOut: [home])
        try scene.app.list.remove(home, everywhere: false)
        #expect(scene.app.list.servers.isEmpty)
        let model = await scene.connectToTokenStep()
        model.tokenText = "nbp_pasted"
        await model.signInWithToken()
        #expect(model.step == .done)
        #expect(scene.app.list.servers == [home])
    }

    // MARK: Sheet

    /// The report about the first sheet can come after the second one was opened.
    @Test func aLateDismissalLeavesTheNextFlowAlone() async throws {
        let scene = try ConnectScene()
        let sheet = ConnectSheet()
        let (first, second) = (scene.connect(), scene.connect())
        sheet.open(first)
        sheet.current = nil
        sheet.open(second)
        sheet.dismissed()
        await first.checkAddress()
        #expect(first.step == .address)
        await second.checkAddress()
        #expect(second.step == .method(browserAvailable: false))

        sheet.current = nil
        sheet.dismissed()
        second.chooseToken()
        second.tokenText = "nbp_pasted"
        await second.signInWithToken()
        #expect(scene.saved == nil)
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
