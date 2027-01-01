import NetBirdKit
import Observation
import UIKit

/// The time iOS gives an app that goes to the background in the middle of something.
protocol BackgroundTime {
    func begin(onExpiry: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    func end(_ task: UIBackgroundTaskIdentifier)
}

struct SystemBackgroundTime: BackgroundTime {
    func begin(onExpiry: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: "Confirmed change", expirationHandler: onExpiry)
    }

    func end(_ task: UIBackgroundTaskIdentifier) { UIApplication.shared.endBackgroundTask(task) }
}

/// Runs every change the user confirmed and that sends something to a server.
///
/// It may finish after a lock, but not whenever it likes: iOS can stop the app in the middle and continue it hours later.
/// So it gets a deadline, and whoever sends has to use a client that is `limited(by:)` it.
@Observable final class ConfirmedChanges {
    static let limit = Duration.seconds(45)

    enum Change: CaseIterable {
        case peer, peerDeletion, user, userDeletion, group, groupDeletion, inviteDeletion
        /// Sent again. Changes nothing on the user.
        case invitation
        /// A new user without anything secret.
        case newUser
        /// A new invite link or user with a password. Only the page that is gone could show the secret.
        case secret
        /// The same, but the link from before may be dead, too.
        case inviteRenewal
        /// Like `secret`, but this one works for whoever finds it, so it has to go.
        case newToken
        case tokenDeletion
        /// The own one of the user of the app.
        case password
        /// Its groups.
        case setupKey
        case setupKeyRevocation, setupKeyDeletion
        /// On or off.
        case policySwitch
        case policyDeletion
        /// A change from the form.
        case policy
        case newPolicy
        /// Like `newToken`.
        case newSetupKey
    }

    /// About a change whose page was gone before the user could see how it ended. Says nothing about names or the server, because it stays
    /// in memory while the app is locked.
    struct Note: Equatable {
        let change: Change
        /// Everything worked as wanted.
        let isDone: Bool
        /// The page went before anything was sent, for example when the app wanted to ask first. Only the form for a policy knows it.
        var isUnsent = false
    }

    private(set) var note: Note?

    /// False while the shield covers the app, in the background and in the app switcher. A change can end meanwhile,
    /// and the lock that takes its page away comes only on the return.
    @ObservationIgnored var isOnScreen = true {
        didSet {
            guard isOnScreen, let (result, isShown) = unseen else { return }
            unseen = nil
            // If the page is still there, the user sees it now.
            if !isShown() { note = result }
        }
    }
    @ObservationIgnored private var unseen: (note: Note, isShown: () -> Bool)?

    @ObservationIgnored private let background: any BackgroundTime
    @ObservationIgnored private let now: @Sendable () -> ContinuousClock.Instant

    init(background: any BackgroundTime = SystemBackgroundTime(), now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.background = background
        self.now = now
    }

    /// For a change whose page is still there after a lock and shows the result.
    func run<Result, Failure>(_ body: (WriteDeadline) async throws(Failure) -> Result) async throws(Failure) -> Result {
        let time = Turn(background)
        defer { time.end() }
        return try await body(WriteDeadline(now() + Self.limit, now: now))
    }

    /// `body` returns whether everything worked as wanted. `isShown` says whether the page is still there. It is asked
    /// at the end, or later if nobody could see the page then.
    func run(_ change: Change, isShown: @escaping () -> Bool, _ body: (WriteDeadline) async -> Bool) async {
        await run(isShown: isShown) { Note(change: change, isDone: await body($0)) }
    }

    /// For a change of which only the answer tells what kind it was.
    func run(isShown: @escaping () -> Bool, _ body: (WriteDeadline) async -> Note) async {
        let result = await run(body)
        if !isShown() { note = result } else if !isOnScreen { unseen = (result, isShown) }
    }

    func forgetNote() { note = nil }

    /// iOS stops the app for good if this is still open when the time is over, and does not like it ended twice.
    private final class Turn {
        private let background: any BackgroundTime
        private var task: UIBackgroundTaskIdentifier?

        init(_ background: any BackgroundTime) {
            self.background = background
            let task = background.begin { [weak self] in self?.end() }
            // Invalid if iOS gives no time. Then the deadline has to do.
            self.task = task == .invalid ? nil : task
        }

        func end() {
            guard let task else { return }
            self.task = nil
            background.end(task)
        }
    }
}
