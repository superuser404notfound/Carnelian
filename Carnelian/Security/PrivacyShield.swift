import Observation
import SwiftUI
import UIKit

/// Hides the app in the app switcher and shows the lock screen.
///
/// Every scene gets its own window above sheets and alerts. It also takes the keyboard away, which iOS draws
/// above every window of the app and which shows suggestions for what was typed. It is there while the scene is not
/// active or the app is locked. The lock screen lives in it as well: under a sheet it would be covered until
/// the sheet has slid away, with the old content in it.
///
/// The time for the lock is counted for the whole app instead, because on the iPad one window can go to the
/// background while another one is in use.
final class PrivacyShield: NSObject {
    private struct Cover {
        let window: UIWindow
        var isActive = false
        /// The window that had the keyboard before.
        weak var earlierKeyWindow: UIWindow?
    }

    private let model: AppModel
    private var covers: [ObjectIdentifier: Cover] = [:]
    private var phases: Task<Void, Never>?

    /// Has to exist before the first scene connects.
    init(model: AppModel, center: NotificationCenter = .default) {
        self.model = model
        super.init()
        // Selectors run at once. Anything that waits a turn could come after the picture for the app switcher.
        let handlers: [(Notification.Name, Selector)] = [
            (UIScene.willConnectNotification, #selector(sceneWillConnect)),
            (UIScene.didDisconnectNotification, #selector(sceneDidDisconnect)),
            (UIScene.didActivateNotification, #selector(sceneDidActivate)),
            (UIScene.willDeactivateNotification, #selector(sceneWillDeactivate)),
            (UIApplication.didEnterBackgroundNotification, #selector(appDidEnterBackground)),
            (UIApplication.willEnterForegroundNotification, #selector(appWillEnterForeground)),
        ]
        for (name, handler) in handlers { center.addObserver(self, selector: handler, name: name, object: nil) }

        phases = Task { [weak self] in
            for await _ in Observations({ model.phase.isLocked }) { self?.update() }
        }
    }

    isolated deinit { phases?.cancel() }

    func window(for scene: UIWindowScene) -> UIWindow? { covers[ObjectIdentifier(scene)]?.window }

    @objc private func sceneWillConnect(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene, scene.session.role == .windowApplication else { return }
        let content = UIHostingController(rootView: CoverView(model: model))
        content.view.backgroundColor = UIColor(resource: .canvas)
        content.view.accessibilityViewIsModal = true
        let window = UIWindow(windowScene: scene)
        window.rootViewController = content
        // Opaque on its own, in case the content is not drawn in time.
        window.backgroundColor = UIColor(resource: .canvas)
        window.accessibilityViewIsModal = true
        // UIKit allows none above this.
        window.windowLevel = UIWindow.Level(10_000_000)
        covers[ObjectIdentifier(scene)] = Cover(window: window)
        update()
    }

    @objc private func sceneDidDisconnect(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene else { return }
        covers.removeValue(forKey: ObjectIdentifier(scene))?.window.isHidden = true
    }

    @objc private func sceneDidActivate(_ notification: Notification) {
        // In case the app's own notice is still to come.
        model.decideLock()
        setActive(true, notification)
    }

    @objc private func sceneWillDeactivate(_ notification: Notification) {
        setActive(false, notification)
    }

    @objc private func appDidEnterBackground() { model.didEnterBackground() }
    @objc private func appWillEnterForeground() { model.willEnterForeground() }

    private func setActive(_ isActive: Bool, _ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene else { return }
        covers[ObjectIdentifier(scene)]?.isActive = isActive
        update()
        // After the lock was decided, so it is known whether the page stays.
        model.changes.isOnScreen = covers.values.contains(where: \.isActive)
    }

    private func update() {
        let isLocked = model.phase.isLocked
        for (id, cover) in covers {
            let isHidden = cover.isActive && !isLocked
            guard cover.window.isHidden != isHidden else { continue }
            if isHidden {
                cover.window.isHidden = true
                // Brings the keyboard back if there was one.
                cover.earlierKeyWindow?.makeKey()
            } else {
                covers[id]?.earlierKeyWindow = cover.window.windowScene?.keyWindow
                cover.window.isHidden = false
                // The keyboard belongs to the key window. Without the animation it is gone before iOS takes
                // the picture for the app switcher.
                UIView.performWithoutAnimation { cover.window.makeKey() }
            }
            // VoiceOver would stay on an element that is gone.
            if cover.isActive { UIAccessibility.post(notification: .screenChanged, argument: nil) }
        }
        // iOS shows the prompt only over an active scene.
        if isLocked, covers.values.contains(where: \.isActive) {
            Task { await model.unlockByItself() }
        }
    }
}

private struct CoverView: View {
    let model: AppModel

    var body: some View {
        Group {
            if model.phase.isLocked {
                LockView(isUnlocking: model.isUnlocking, problem: model.unlockProblem) {
                    Task { await model.unlock() }
                }
            } else {
                Text(verbatim: "Carnelian")
                    .font(.largeTitle.bold())
                    .foregroundStyle(Theme.accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        // Stays in place while the keyboard goes.
        .ignoresSafeArea(.keyboard)
    }
}

struct LockView: View {
    let isUnlocking: Bool
    let problem: UnlockProblem?
    let unlock: () -> Void

    var body: some View {
        MessageView(
            symbol: "lock.fill",
            title: LocalizedStringResource("Carnelian is locked", comment: "Title of the lock screen. Carnelian is the app's name. 'Locked' is meant like the passcode lock of an iPhone. It has nothing to do with blocking a user."),
            text: problemText
        ) {
            Button(action: unlock) {
                HStack(spacing: 10) {
                    if isUnlocking {
                        ProgressView()
                            .tint(Theme.onAccent)
                    }
                    Text("Unlock", comment: "Button on the lock screen. Asks for Face ID, Touch ID or the passcode. 'Locked' is meant like the passcode lock of an iPhone. It has nothing to do with blocking a user.")
                }
            }
            .buttonStyle(FilledButtonStyle())
            .disabled(isUnlocking)
        }
        .onChange(of: problem) {
            if let problemText { AccessibilityNotification.Announcement(String(localized: problemText)).post() }
        }
    }

    private var problemText: LocalizedStringResource? {
        switch problem {
        case .noPasscode:
            LocalizedStringResource("This device has no passcode. Carnelian keeps server logins only on a device that has one. Set a passcode in the Settings app, then try again.", comment: "On the lock screen, when the device has no passcode and therefore cannot unlock the app.")
        case .notRecognized:
            LocalizedStringResource("This device could not confirm that it is you. Try again.", comment: "On the lock screen, after Face ID, Touch ID and the passcode failed.")
        case nil:
            nil
        }
    }
}

#Preview("Light") { LockView(isUnlocking: false, problem: nil) {}.background(Theme.background) }
#Preview("Dark") { LockView(isUnlocking: true, problem: nil) {}.background(Theme.background).preferredColorScheme(.dark) }
#Preview("Largest text") { LockView(isUnlocking: false, problem: .noPasscode) {}.background(Theme.background).dynamicTypeSize(.accessibility5) }
