import LocalAuthentication
import SwiftUI
import Testing
import UIKit
@testable import Carnelian

/// Takes what is typed, like a text field, but without a keyboard. Building the system's one for the first time blocks
/// the main thread in UIKit, 17 s on a fresh simulator and more than a minute on a busy Mac.
private final class Typing: UIView {
    override var canBecomeFirstResponder: Bool { true }
}

/// The shield in the scene the tests run in, driven by the notifications iOS sends.
@Suite(.timeLimit(.minutes(1)))
struct PrivacyShieldTests {
    private let center = NotificationCenter()
    private let scene: UIWindowScene
    private let app: TestApp
    private let shield: PrivacyShield

    init() throws {
        scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        app = try TestApp([server("home")])
        shield = PrivacyShield(model: app.model, center: center)
    }

    private func post(_ name: Notification.Name) { center.post(name: name, object: scene) }

    private func connect() throws -> UIWindow {
        post(UIScene.willConnectNotification)
        return try #require(shield.window(for: scene))
    }

    private func leave(for duration: Duration) {
        post(UIScene.willDeactivateNotification)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        app.wait(duration)
    }

    @Test func coversWheneverTheSceneIsNotActive() async throws {
        await app.model.unlock()
        let cover = try connect()
        #expect(!cover.isHidden)
        post(UIScene.didActivateNotification)
        #expect(cover.isHidden)
        post(UIScene.willDeactivateNotification)
        #expect(!cover.isHidden)
        post(UIScene.didActivateNotification)
        #expect(cover.isHidden)
    }

    @Test func liesAboveEverythingAndLetsNothingThrough() throws {
        let cover = try connect()
        #expect(cover.windowLevel > .alert)
        #expect(cover.backgroundColor?.cgColor.alpha == 1)
        #expect(cover.frame == scene.effectiveGeometry.coordinateSpace.bounds)
        #expect(cover.rootViewController?.view.accessibilityViewIsModal == true)
    }

    /// A secret page is a sheet, and the share sheet lies on top of it. UIKit puts both into the window they come from.
    @Test func coversSheetsAndTheShareSheet() async throws {
        await app.model.unlock()
        let cover = try connect()
        post(UIScene.didActivateNotification)
        let content = UIWindow(windowScene: scene)
        let root = UIViewController()
        content.rootViewController = root
        content.isHidden = false
        let page = UIViewController()
        root.present(page, animated: false)
        let sheet = UIActivityViewController(activityItems: ["made up"], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = page.view
        page.present(sheet, animated: false)
        // The first share sheet after the start of a simulator blocks the main thread for seconds.
        await wait(atMost: .seconds(20)) { sheet.view.window != nil }

        post(UIScene.willDeactivateNotification)
        #expect(!cover.isHidden)
        for view in [page.view, sheet.view] {
            #expect(try #require(view?.window).windowLevel < cover.windowLevel)
            #expect(view?.window?.windowScene === cover.windowScene)
        }
        content.isHidden = true
        root.dismiss(animated: false)
    }

    /// iOS draws the keyboard above every window, with suggestions for what was typed. It belongs to the key window and
    /// its first responder, so these two decide.
    @Test func takesTheKeyboardAwayAndGivesItBack() async throws {
        await app.model.unlock()
        let cover = try connect()
        post(UIScene.didActivateNotification)
        let content = UIWindow(windowScene: scene)
        let field = Typing()
        content.rootViewController = UIViewController()
        content.rootViewController?.view.addSubview(field)
        content.makeKeyAndVisible()
        #expect(field.becomeFirstResponder())

        post(UIScene.willDeactivateNotification)
        #expect(cover.isKeyWindow)
        post(UIScene.didActivateNotification)
        #expect(content.isKeyWindow)
        #expect(field.isFirstResponder)
        content.isHidden = true
    }

    @Test func aLongTripEndsAtTheLockScreen() async throws {
        await app.model.unlock()
        let cover = try connect()
        post(UIScene.didActivateNotification)
        leave(for: .seconds(60))
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(app.model.phase.text == "locked")
        #expect(!cover.isHidden)
        app.authenticator.outcome = .cancelled
        post(UIScene.didActivateNotification)
        #expect(!cover.isHidden)
    }

    /// The scene may become active without the app's notice having arrived.
    @Test func theLockIsDecidedBeforeTheContentShows() async throws {
        await app.model.unlock()
        let cover = try connect()
        post(UIScene.didActivateNotification)
        leave(for: .seconds(60))
        post(UIScene.didActivateNotification)
        #expect(app.model.phase.text == "locked")
        #expect(!cover.isHidden)
    }

    @Test func aShortTripShowsTheContentAgain() async throws {
        await app.model.unlock()
        let cover = try connect()
        post(UIScene.didActivateNotification)
        leave(for: .seconds(59))
        #expect(!cover.isHidden)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(!cover.isHidden)
        post(UIScene.didActivateNotification)
        #expect(cover.isHidden)
        #expect(app.model.phase.text == "ready home user-one")
    }

    @Test func asksOnceWhenTheLockScreenAppears() async throws {
        app.authenticator.outcome = .cancelled
        let cover = try connect()
        #expect(app.authenticator.contexts.isEmpty)
        post(UIScene.didActivateNotification)
        await app.authenticator.gate.waitForArrival()
        // Face ID takes the scene's focus and gives it back.
        for _ in 0..<3 {
            post(UIScene.willDeactivateNotification)
            post(UIScene.didActivateNotification)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(app.authenticator.contexts.count == 1)
        #expect(!cover.isHidden)
    }

    @Test func goesOnceUnlockedAndComesBackWithTheLock() async throws {
        let cover = try connect()
        post(UIScene.didActivateNotification)
        await wait { cover.isHidden }
        #expect(app.model.phase.text != "locked")
        app.model.lock()
        await wait { !cover.isHidden }
        #expect(app.model.phase.text == "locked")
    }

    @Test func aClosedSceneLetsItsWindowGo() throws {
        _ = try connect()
        post(UIScene.didDisconnectNotification)
        #expect(shield.window(for: scene) == nil)
    }
}
