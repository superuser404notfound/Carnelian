import LinkPresentation
import NetBirdKit
import SwiftUI

/// A secret while it is on screen, and nowhere else. Give it to `SessionReads.watch(_:as:)` before anything else, so a lock
/// takes it away however long somebody holds this.
@Observable final class ShownSecret: Identifiable, LockObserving {
    /// What it is and for whom. Nothing secret in here, it stays after a lock.
    enum Kind: Equatable {
        case inviteLink(email: String, expiresAt: Date?)
        case password(email: String)
        /// `user` is the name of the service user it is for, nil for the user of the app.
        case accessToken(user: String?, expiresAt: Date?)
        /// `name` is what the list calls it.
        case setupKey(name: String, expiresAt: Date?)
    }

    let kind: Kind
    /// Nil after a lock, or once the page was away for too long.
    var text: String? { secret?.text }
    /// The user copied it, or something in the share sheet took it. Nobody knows whether it arrived anywhere.
    var wasTaken: Bool { wasShared || isCopied }
    private var wasShared = false
    /// When iOS takes the copy out of the clipboard. Nil without one.
    private(set) var copyEnds: Date?
    var isCopied: Bool { copyEnds.map { now() < $0 } ?? false }
    /// In its own type, which hides it from descriptions and mirrors.
    private var secret: Secret?

    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var isClosed = false
    /// The page has gone, and no new one has come yet.
    @ObservationIgnored private var isAway = false
    @ObservationIgnored private var departures = 0
    @ObservationIgnored private var wasAwayTooLong = false
    /// How long it may wait for its page to come back.
    @ObservationIgnored private let patience: Duration

    /// The secret went, and nobody has it. Not called after a lock.
    @ObservationIgnored var onLoss: (_ wasCopied: Bool) -> Void = { _ in }

    init(_ secret: Secret, kind: Kind, patience: Duration = .seconds(10), now: @escaping () -> Date = { .now }) {
        self.secret = secret
        self.kind = kind
        self.patience = patience
        self.now = now
    }

    isolated deinit { if isPending { onLoss(copyEnds != nil) } }

    func appDidLock() { secret = nil }

    // MARK: The page

    /// Nobody has it, and nobody has closed the page. iOS can take a sheet away by itself.
    var isPending: Bool { text != nil && !wasTaken && !isClosed }

    /// In place of the secret. A page can come back after its time is up, if another sheet was in its way.
    var goneText: LocalizedStringResource {
        wasAwayTooLong
            ? LocalizedStringResource("This page was closed for too long, so this is gone.", comment: "In place of an invite link, a password, an access token or a setup key, if iOS closed the page by itself and it came back late.")
            : LocalizedStringResource("Carnelian was locked, so this is gone.", comment: "In place of an invite link, a password, an access token or a setup key.")
    }

    func pageAppeared() { isAway = false }
    /// The user is done with it.
    func close() { isClosed = true }

    /// For whoever still holds this when the page has gone. True if it has to open again, which is not tried forever.
    func comesBack() -> Bool {
        guard isPending else { return false }
        forgetUnlessBack()
        return departures <= 5
    }

    /// The page has gone. Without a new one the secret goes too.
    func forgetUnlessBack() {
        // The list below can go with the page, and then both say so.
        guard !isAway else { return }
        isAway = true
        departures += 1
        Task { [weak self, departures, patience] in
            try? await Task.sleep(for: patience)
            guard let self, isAway, departures == self.departures, isPending else { return }
            onLoss(copyEnds != nil)
            wasAwayTooLong = true
            secret = nil
        }
    }

    // MARK: Taking it

    func copy(to pasteboard: any PasteboardAccess = UIPasteboard.general) {
        guard let text else { return }
        let time = now()
        SecretClipboard.copy(text, to: pasteboard, now: time)
        copyEnds = time.addingTimeInterval(SecretClipboard.lifetime)
    }

    /// `isCompleted` is false when the user only looked at the share sheet.
    func shared(isCompleted: Bool) { if isCompleted { wasShared = true } }

    /// The question before the page closes. Nil if there is nothing to lose any more.
    /// `wayBack` is what to do about a lost one, if there is any advice.
    func closeWarning(wayBack: LocalizedStringResource? = nil, close: @escaping () -> Void) -> ChangeWarning? {
        guard text != nil, !wasTaken else { return nil }
        return ChangeWarning(title: kind.closeTitle, consequence: kind.closeText(wasCopied: copyEnds != nil, wayBack: wayBack), selfLockout: nil, actionTitle: Self.closeAction) { close() }
    }

    func shareWarning(share: @escaping () -> Void) -> ChangeWarning? {
        guard text != nil else { return nil }
        return ChangeWarning(title: kind.shareTitle, consequence: kind.shareText, selfLockout: nil, actionTitle: Self.shareAction) { share() }
    }

    private static let closeAction = LocalizedStringResource("Close anyway", comment: "Button that closes a page with a secret that was neither copied nor shared.")
    static let shareAction = LocalizedStringResource("Share", comment: "Button that opens the share sheet for an invite link, a password, an access token or a setup key.")
}

extension ShownSecret.Kind {
    var title: LocalizedStringResource {
        switch self {
        case .inviteLink: LocalizedStringResource("Invite link", comment: "A link with which somebody sets their password and becomes a user. Title of the page that shows it once, and the choice in the form for a new user.")
        case .password: LocalizedStringResource("New password", comment: "Title of the page that shows the password of a new user once, and label of the field for the own new password.")
        case .accessToken: Self.accessTokenTitle
        case .setupKey: Self.setupKeyTitle
        }
    }

    static let setupKeyTitle = LocalizedStringResource("New setup key", comment: "Title of the form for a new setup key, the button that opens it, and the page that shows the key once. 'Setup key' is a NetBird term.")
    static let setupKeyPower = LocalizedStringResource("Whoever has this key can add devices to your network.", comment: "Above a new setup key, and in the question before it is shared.")

    static let accessTokenTitle = LocalizedStringResource("New access token", comment: "Title of the form for a new access token, the button that opens it, and the page that shows the token once.")

    /// What somebody can do with it. `user` as in `accessToken`.
    static func tokenPower(user: String?) -> LocalizedStringResource {
        guard let user else { return LocalizedStringResource("Whoever has this token can do everything in NetBird that you can do.", comment: "In the form for a new access token, above the token, and in the question before it is shared.") }
        return LocalizedStringResource("Whoever has this token can do everything in NetBird that \(user.withBreakPoints) can do.", comment: "In the form for a new access token of a service user, above the token, and in the question before it is shared. The placeholder is the name of the service user.")
    }

    /// Who gets it and what they do with it.
    var purpose: [LocalizedStringResource] {
        switch self {
        case .inviteLink(let email, let expiresAt):
            var sentences = [LocalizedStringResource("Send this link to \(email.withBreakPoints). This person chooses a password there and is a user of this network after that.", comment: "Above a new invite link. The placeholder is an email address. 'There' is the page that the link opens.")]
            if let expiresAt {
                sentences.append(LocalizedStringResource("It works once, until \(expiresAt.formatted(date: .long, time: .shortened)).", comment: "Above a new invite link. The placeholder is a date with the time."))
            }
            return sentences
        case .password(let email):
            return [LocalizedStringResource("The server made up this password for \(email.withBreakPoints). This person signs in with the email address and this password.", comment: "Above the password of a new user. The placeholder is an email address.")]
        case .accessToken(let user, let expiresAt):
            return [Self.tokenPower(user: user), expiresAt.map {
                LocalizedStringResource("It works until \($0.formatted(date: .long, time: .shortened)).", comment: "Above a new access token or a new setup key. The placeholder is a date with the time.")
            }].compactMap(\.self)
        case .setupKey(_, let expiresAt):
            return [Self.setupKeyPower, expiresAt.map {
                LocalizedStringResource("It works until \($0.formatted(date: .long, time: .shortened)).", comment: "Above a new access token or a new setup key. The placeholder is a date with the time.")
            }].compactMap(\.self)
        }
    }

    /// In place of the secret for VoiceOver, which would read it out for everybody around.
    var spoken: LocalizedStringResource {
        switch self {
        case .inviteLink: LocalizedStringResource("The link. VoiceOver does not read it out, but you can copy or share it.", comment: "Only spoken by VoiceOver, on a new invite link.")
        case .password: LocalizedStringResource("The password. VoiceOver does not read it out, but you can copy or share it.", comment: "Only spoken by VoiceOver, on the password of a new user.")
        case .accessToken: LocalizedStringResource("The token. VoiceOver does not read it out, but you can copy or share it.", comment: "Only spoken by VoiceOver, on a new access token.")
        case .setupKey: LocalizedStringResource("The key. VoiceOver does not read it out, but you can copy or share it.", comment: "Only spoken by VoiceOver, on a new setup key.")
        }
    }

    /// What to do if it is lost, by what the user may do in the current session. For `SecretPage`.
    func wayBack(in session: ServerSession) -> LocalizedStringResource {
        switch self {
        case .inviteLink where session.renewsInvites: LocalizedStringResource("If you need a link later, renew the invite.", comment: "On the page of an invite link that is shown only once, and in the question before it closes.")
        case .inviteLink: LocalizedStringResource("If you need a link later, somebody who may change users has to renew the invite.", comment: "On the page of an invite link that is shown only once, and in the question before it closes, if the user of the app may not renew invites.")
        case .password where session.deletesUsers: LocalizedStringResource("If it gets lost, delete the user, then create the user again.", comment: "On the page of a password that is shown only once, and in the question before it closes. 'It' is the password.")
        case .password: LocalizedStringResource("If it gets lost, somebody who may delete users has to delete this user. After that you can create the user again.", comment: "On the page of a password that is shown only once, and in the question before it closes, if the user of the app is not allowed to delete users. 'It' is the password.")
        case .accessToken where session.allows(.delete, module: UserRights.tokens): LocalizedStringResource("If it gets lost, delete the token in the list and create a new one.", comment: "On the page of an access token that is shown only once, and in the question before it closes.")
        case .accessToken(user: nil, _): LocalizedStringResource("If it gets lost, you need a new one. Only you can delete the lost one, with read-only mode off and a role that allows it.", comment: "On the page of an access token of the user of the app that is shown only once, and in the question before it closes, if they may not delete it now.")
        case .accessToken: LocalizedStringResource("If it gets lost, you need a new one. Somebody who may delete access tokens should delete the lost one.", comment: "On the page of an access token that is shown only once, and in the question before it closes, if it is for a service user and the user of the app may not delete access tokens.")
        case .setupKey where SetupKeyRights(session).deletes: LocalizedStringResource("If it gets lost, delete the setup key and create a new one.", comment: "On the page of a setup key that is shown only once, and in the question before it closes.")
        case .setupKey: LocalizedStringResource("If it gets lost, you need a new one. Somebody who may delete setup keys should delete the lost one.", comment: "On the page of a setup key that is shown only once, and in the question before it closes, if the user of the app may not delete setup keys.")
        }
    }

    static func once(wayBack: LocalizedStringResource?) -> LocalizedStringResource {
        LocalizedStringResource(paragraphs: [
            LocalizedStringResource("Carnelian shows this only once. It is gone when you close this page or when the app locks.", comment: "Notice below an invite link, a password, an access token or a setup key."),
            wayBack,
        ].compactMap(\.self))
    }

    var shareTitle: LocalizedStringResource {
        switch self {
        case .inviteLink: LocalizedStringResource("Share the link?", comment: "Title of the question before an invite link is shared.")
        case .password: LocalizedStringResource("Share the password?", comment: "Title of the question before the password of a new user is shared.")
        case .accessToken: LocalizedStringResource("Share the token?", comment: "Title of the question before an access token is shared.")
        case .setupKey: LocalizedStringResource("Share the key?", comment: "Title of the question before a setup key is shared.")
        }
    }

    var shareText: LocalizedStringResource {
        switch self {
        case .inviteLink(let email, _): LocalizedStringResource("Whoever has this link can use it and get into your network as \(email.withBreakPoints).", comment: "Question before an invite link is shared. The placeholder is an email address.")
        case .password(let email): LocalizedStringResource("Whoever has this password can sign in as \(email.withBreakPoints).", comment: "Question before the password of a new user is shared. The placeholder is an email address.")
        case .accessToken(let user, _): Self.tokenPower(user: user)
        case .setupKey: Self.setupKeyPower
        }
    }

    var closeTitle: LocalizedStringResource {
        switch self {
        case .inviteLink: LocalizedStringResource("Close without the link?", comment: "Title of the question before the page with an invite link closes.")
        case .password: LocalizedStringResource("Close without the password?", comment: "Title of the question before the page with a password closes.")
        case .accessToken: LocalizedStringResource("Close without the token?", comment: "Title of the question before the page with an access token closes.")
        case .setupKey: LocalizedStringResource("Close without the key?", comment: "Title of the question before the page with a setup key closes.")
        }
    }

    /// `wasCopied` is about a copy that is gone from the clipboard by now.
    func closeText(wasCopied: Bool, wayBack: LocalizedStringResource?) -> LocalizedStringResource {
        LocalizedStringResource(paragraphs: [
            wasCopied
                ? LocalizedStringResource("The copy is no longer in the clipboard, and you have not shared it. Carnelian cannot show it again.", comment: "Question before the page with an invite link, a password, an access token or a setup key closes. A copy leaves the clipboard after a minute.")
                : LocalizedStringResource("You have neither copied nor shared it, and Carnelian cannot show it again.", comment: "In the question before a page closes that shows something only once. 'It' is an invite link, a password, an access token or a setup key. Write it so that it fits all four, for example without a pronoun."),
            wayBack,
        ].compactMap(\.self))
    }
}

/// Shows a secret once. Made for a sheet of its own or in place of the form that made the secret.
struct SecretPage: View {
    let secret: ShownSecret
    /// What to do about a lost one, in the words of the current session. Nil if there is nothing special to say.
    let wayBack: LocalizedStringResource?
    let done: () -> Void
    @State private var warning: ChangeWarning?
    /// What the answered question asked for. It happens once the question is off the screen, it would be left without its page.
    @State private var next: Next?
    @State private var wantsToShare = false
    /// Follows the secret, which does not say by itself when the minute is over.
    @State private var isCopied = false

    private enum Next { case close, share }

    init(secret: ShownSecret, wayBack: LocalizedStringResource? = nil, done: @escaping () -> Void) {
        self.secret = secret
        self.wayBack = wayBack
        self.done = done
    }

    private static let copied = LocalizedStringResource("Copied", comment: "Below the button 'Copy', after a secret was copied.")

    var body: some View {
        NavigationStack {
            Page {
                Heading(secret.kind.title)
                if let text = secret.text {
                    shown(text)
                } else {
                    Text(plain: secret.goneText)
                }
            }
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar { DoneButton(action: close) }
        }
        .tint(Theme.accent)
        .task(id: secret.copyEnds) {
            guard let end = secret.copyEnds else { return }
            // The clock of the device can be set back meanwhile, so it looks again.
            // Without a tolerance iOS wakes it seconds late, and "Copied" stays longer than the copy.
            while secret.isCopied, !Task.isCancelled { try? await Task.sleep(for: .seconds(max(end.timeIntervalSinceNow, 0.1)), tolerance: .zero) }
            if !Task.isCancelled { isCopied = false }
        }
        .interactiveDismissDisabled()
        .onAppear { secret.pageAppeared() }
        .confirmChange(item: $warning) {
            guard let next else { return }
            self.next = nil
            switch next {
            case .close: finish()
            case .share: wantsToShare = true
            }
        }
    }

    @ViewBuilder private func shown(_ text: String) -> some View {
        Text(plain: LocalizedStringResource(paragraphs: secret.kind.purpose))
        Card {
            // Not selectable: the system's own "Copy" would leave it in the clipboard, on every device of the user.
            Text(name: text)
                .font(.body.monospaced())
                // Right on the text. An element around it that ignores its children still had the secret below it.
                .accessibilityLabel(Text(plain: secret.kind.spoken))
                .padding(14)
        }
        WorkButton(LocalizedStringResource("Copy", comment: "Button that copies an invite link, a password, an access token or a setup key.")) {
            secret.copy()
            isCopied = secret.isCopied
            announce([Self.copied])
        }
        PlainButton(LocalizedStringResource("Share…", comment: "Button that asks before it opens the share sheet for an invite link, a password, an access token or a setup key.")) {
            warning = secret.shareWarning { next = .share }
        }
        .background { ShareSheet(secret: secret, isRequested: $wantsToShare, isAsking: warning != nil) }
        if isCopied { StatusLabel(Self.copied, symbol: "checkmark", tone: .positive) }
        Text("What you copy does not go to your other devices, and it leaves the clipboard after a minute.", comment: "Below the button 'Copy' on the page with an invite link, a password, an access token or a setup key. iOS can share the clipboard with other devices of the same person, and this copy is left out of that.")
            .foregroundStyle(Theme.secondaryInk)
        Notice { Text(plain: ShownSecret.Kind.once(wayBack: wayBack)) }
    }

    private func close() {
        if let question = secret.closeWarning(wayBack: wayBack, close: { next = .close }) { warning = question } else { finish() }
    }

    private func finish() {
        secret.close()
        done()
    }
}

/// Not `ShareLink`: it cannot leave out the system's "Copy", and for a link it would ask the dashboard for a preview, with
/// the token in the address. Not in a SwiftUI sheet either, an iPad shows an empty one there. It wants a popover, which
/// points to the view this is the background of.
struct ShareSheet: UIViewControllerRepresentable {
    let secret: ShownSecret
    /// Only the wish. It is false again as soon as the sheet comes in, so nothing depends on hearing when it has gone: iOS
    /// says nothing when somebody cancels in Reminders, and may say "not completed" while the sheet is still open.
    @Binding var isRequested: Bool
    /// The question before sharing or closing lies on top of the page.
    var isAsking = false

    final class Coordinator {
        private let secret: ShownSecret
        private weak var sheet: UIViewController?
        /// Below the share sheet and what it opened, once the sheet is there. An activity may take the sheet away and come in
        /// its place, so this stays, and `close()` looks for itself.
        private weak var presenter: UIViewController?
        private(set) var isClosed = false
        private weak var below: UIViewController?
        private var wasModal = false

        /// Between two looks after a lock.
        private let pause: Duration

        private var isLooking = false

        init(_ secret: ShownSecret, pause: Duration = .milliseconds(400)) {
            self.secret = secret
            self.pause = pause
            closeAtLock()
        }

        /// The sheet hears of the lock itself, in case SwiftUI is late with taking the view away.
        private func closeAtLock() {
            withObservationTracking { _ = secret.text } onChange: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if self.secret.text == nil { self.close() } else { self.closeAtLock() }
                }
            }
        }

        /// With something on top of a sheet, UIKit does not ask the sheet whether a tap beside it may close it, but the
        /// controller below (`-[UIPresentationController _isModal]` in iOS 27.2). On an iPad such a tap sometimes gets past the
        /// share sheet, and it took the page with the secret away. A question on top of the page is the same. Nobody says when
        /// the share sheet has gone, so this stays as long as the page.
        func keepPage(of controller: UIViewController) {
            guard below == nil, let below = controller.presentingViewController else { return }
            wasModal = below.isModalInPresentation
            below.isModalInPresentation = true
            self.below = below
        }

        private func releasePage() {
            below?.isModalInPresentation = wasModal
            below = nil
        }

        func present(_ sheet: UIViewController, from controller: UIViewController) {
            self.sheet = sheet
            keepPage(of: controller)
            // iOS brings the share sheet in a little later, nobody presents it until then.
            controller.present(sheet, animated: true) { [weak sheet] in
                self.presenter = sheet?.presentingViewController ?? self.presenter
                // Locked in between.
                if self.isClosed { self.close() }
            }
        }

        /// From below, so everything goes. The share sheet itself would only close what lies on top of it, like a mail with
        /// the secret in it, and stay.
        func close() {
            isClosed = true
            releasePage()
            guard let presenter = sheet?.presentingViewController ?? presenter else { return }
            Self.clear(presenter)
            // Without a lock the page may live on with something else in it, like the list of invites and its questions.
            guard secret.text == nil, !isLooking else { return }
            isLooking = true
            // A mail can still be on its way when the share sheet has gone. The page of this secret presents nothing else any
            // more, and what opens after unlocking has another one below it.
            Task { [weak presenter, pause] in
                var looks = 0
                let before = NSHashTable<UIView>.weakObjects()
                while true {
                    try? await Task.sleep(for: pause)
                    guard let presenter else { return }
                    looks += 1
                    let isOpen = presenter.presentedViewController != nil
                    // UIKit closes nothing while a page is on its way in or out, it waits for the end of that. One that never
                    // got there was seen once on an iPad, 11 s after a lock. Taking away what moves ends it. Once more after
                    // that, an iPhone counts a page as closed while its picture still waits for the end.
                    // Only what moves with it: the rest of the window has nothing to do with it, and this can go on for long.
                    let onTop = Self.containers(on: presenter), all = before.allObjects + onTop
                    if looks > Self.patience, !all.isEmpty {
                        all.forEach { Self.stop($0.layer) }
                        Self.stopFrame(of: presenter)
                    }
                    before.removeAllObjects()
                    onTop.forEach(before.add)
                    // Nothing came, or everything went.
                    guard isOpen || looks < Self.looks else { return }
                    if looks == Self.looks { SafeLog.event("page over a secret still open after a lock") }
                    Self.clear(presenter)
                }
            }
        }

        /// About ten seconds for a mail to turn up, it takes a moment to start on an old device. What is there after that is
        /// asked to go for as long as it stays.
        private static let looks = 25
        /// A page is in or out after half a second, on a busy device after a few. These looks leave it that time. The lock
        /// screen is above everything that stops after them.
        private static let patience = 3

        private static func clear(_ presenter: UIViewController) {
            // Without anything on top, UIKit would close the presenter itself.
            if presenter.presentedViewController != nil { presenter.dismiss(animated: false) }
        }

        /// What UIKit puts around each page on top of the presenter, with its shadow and the dimmed rest. From the view up: on an
        /// iPad the share sheet says that it has no `containerView`.
        private static func containers(on presenter: UIViewController) -> [UIView] {
            guard let below = presenter.viewIfLoaded else { return [] }
            return sequence(first: presenter, next: \.presentedViewController).dropFirst().compactMap { page in
                guard var view = page.viewIfLoaded, view.window != nil else { return nil }
                while let outer = view.superview, !below.isDescendant(of: outer) { view = outer }
                return view
            }
        }

        /// UIKit dims and moves the page below as well, and waits for that too. Not the page itself, only what is around it.
        private static func stopFrame(of presenter: UIViewController) {
            guard var inner = presenter.viewIfLoaded else { return }
            while let outer = inner.superview, !(outer is UIWindow) {
                outer.layer.removeAllAnimations()
                for view in outer.subviews where view !== inner { stop(view.layer) }
                inner = outer
            }
        }

        private static func stop(_ layer: CALayer) {
            layer.removeAllAnimations()
            layer.sublayers?.forEach(stop)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(secret) }
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    /// The page loses this view when the secret goes, and the open sheet goes with it.
    static func dismantleUIViewController(_ controller: UIViewController, coordinator: Coordinator) {
        coordinator.close()
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        if isAsking { context.coordinator.keepPage(of: controller) }
        guard isRequested, controller.presentedViewController == nil else { return }
        // The wish must not change during the update.
        Task { [secret, $isRequested, coordinator = context.coordinator] in
            guard $isRequested.wrappedValue, !coordinator.isClosed else { return }
            $isRequested.wrappedValue = false
            let sheet = UIActivityViewController(activityItems: [SharedSecret(secret)], applicationActivities: nil)
            sheet.excludedActivityTypes = [.copyToPasteboard]
            sheet.completionWithItemsHandler = { _, isCompleted, _, _ in secret.shared(isCompleted: isCompleted) }
            sheet.popoverPresentationController?.sourceView = controller.view
            coordinator.present(sheet, from: controller)
        }
    }
}

/// Tells the share sheet what it is without showing it, and has nothing left to give after a lock.
final class SharedSecret: NSObject, UIActivityItemSource {
    private let secret: ShownSecret

    init(_ secret: ShownSecret) { self.secret = secret }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { "" }

    func activityViewController(_ controller: UIActivityViewController, itemForActivityType type: UIActivity.ActivityType?) -> Any? { secret.text }

    func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = String(localized: secret.kind.title)
        return metadata
    }
}
