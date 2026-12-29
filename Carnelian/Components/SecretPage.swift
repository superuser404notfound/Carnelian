import LinkPresentation
import NetBirdKit
import SwiftUI

/// A secret while it is on screen, and nowhere else. Give it to `SessionReads.watch(_:)` before anything else, so a lock
/// takes it away however long somebody holds this.
@Observable final class ShownSecret: Identifiable, LockObserving {
    /// What it is and for whom. Nothing secret in here, it stays after a lock.
    enum Kind: Equatable {
        case inviteLink(email: String, expiresAt: Date?)
        case password(email: String)
    }

    let kind: Kind
    /// Nil after a lock.
    var text: String? { secret?.text }
    /// The user copied it, or something in the share sheet took it. Nobody knows whether it arrived anywhere.
    private(set) var wasTaken = false
    /// In its own type, which hides it from descriptions and mirrors.
    private var secret: Secret?

    init(_ secret: Secret, kind: Kind) {
        self.secret = secret
        self.kind = kind
    }

    func appDidLock() { secret = nil }

    func copy(to pasteboard: any PasteboardAccess = UIPasteboard.general) {
        guard let text else { return }
        SecretClipboard.copy(text, to: pasteboard)
        wasTaken = true
    }

    /// `isCompleted` is false when the user only looked at the share sheet.
    func shared(isCompleted: Bool) { if isCompleted { wasTaken = true } }

    /// The question before the page closes. Nil if there is nothing to lose any more.
    func closeWarning(close: @escaping () -> Void) -> ChangeWarning? {
        guard text != nil, !wasTaken else { return nil }
        return ChangeWarning(title: kind.closeTitle, consequence: kind.closeText, selfLockout: nil, actionTitle: Self.closeAction) { close() }
    }

    func shareWarning(share: @escaping () -> Void) -> ChangeWarning? {
        guard text != nil else { return nil }
        return ChangeWarning(title: kind.shareTitle, consequence: kind.shareText, selfLockout: nil, actionTitle: Self.shareAction) { share() }
    }

    private static let closeAction = LocalizedStringResource("Close anyway", comment: "Button that closes a page with a secret that was neither copied nor shared.")
    static let shareAction = LocalizedStringResource("Share", comment: "Button that opens the share sheet for an invite link or a password.")
}

extension ShownSecret.Kind {
    var title: LocalizedStringResource {
        switch self {
        case .inviteLink: LocalizedStringResource("Invite link", comment: "A link with which somebody sets their password and becomes a user. Title of the page that shows it once, and the choice in the form for a new user.")
        case .password: LocalizedStringResource("New password", comment: "Title of the page that shows the password of a new user once.")
        }
    }

    /// Who gets it and what they do with it.
    var purpose: [LocalizedStringResource] {
        switch self {
        case .inviteLink(let email, let expiresAt):
            var sentences = [LocalizedStringResource("Send this link to \(email.withBreakPoints). They choose their password there and then are a user of this network.", comment: "Above a new invite link. The placeholder is an email address.")]
            if let expiresAt {
                sentences.append(LocalizedStringResource("It works once, until \(expiresAt.formatted(date: .long, time: .shortened)).", comment: "Above a new invite link. The placeholder is a date with the time."))
            }
            return sentences
        case .password(let email):
            return [LocalizedStringResource("The server made up this password for \(email.withBreakPoints). They sign in with the email address and this password.", comment: "Above the password of a new user. The placeholder is an email address.")]
        }
    }

    /// In place of the secret for VoiceOver, which would read it out for everybody around.
    var spoken: LocalizedStringResource {
        switch self {
        case .inviteLink: LocalizedStringResource("The link. VoiceOver does not read it out, but you can copy or share it.", comment: "Only spoken by VoiceOver, on a new invite link.")
        case .password: LocalizedStringResource("The password. VoiceOver does not read it out, but you can copy or share it.", comment: "Only spoken by VoiceOver, on the password of a new user.")
        }
    }

    /// What to do if it is lost.
    private var wayBack: LocalizedStringResource {
        switch self {
        case .inviteLink: LocalizedStringResource("If you need a link later, renew the invite.", comment: "On the page of an invite link that is shown only once, and in the question before it closes.")
        case .password: LocalizedStringResource("If it gets lost, delete the user and create them again.", comment: "On the page of a password that is shown only once, and in the question before it closes.")
        }
    }

    var once: LocalizedStringResource {
        LocalizedStringResource(paragraphs: [
            LocalizedStringResource("Carnelian shows this only once. It is gone when you close this page or when the app locks.", comment: "Notice below an invite link, a password or an access token."),
            wayBack,
        ])
    }

    var shareTitle: LocalizedStringResource {
        switch self {
        case .inviteLink: LocalizedStringResource("Share the link?", comment: "Title of the question before an invite link is shared.")
        case .password: LocalizedStringResource("Share the password?", comment: "Title of the question before the password of a new user is shared.")
        }
    }

    var shareText: LocalizedStringResource {
        switch self {
        case .inviteLink(let email, _): LocalizedStringResource("Whoever has this link can use it and get into your network as \(email.withBreakPoints).", comment: "Question before an invite link is shared. The placeholder is an email address.")
        case .password(let email): LocalizedStringResource("Whoever has this password can sign in as \(email.withBreakPoints).", comment: "Question before the password of a new user is shared. The placeholder is an email address.")
        }
    }

    var closeTitle: LocalizedStringResource {
        switch self {
        case .inviteLink: LocalizedStringResource("Close without the link?", comment: "Title of the question before the page with an invite link closes.")
        case .password: LocalizedStringResource("Close without the password?", comment: "Title of the question before the page with a password closes.")
        }
    }

    var closeText: LocalizedStringResource {
        LocalizedStringResource(paragraphs: [
            LocalizedStringResource("You have neither copied nor shared it, and Carnelian cannot show it again.", comment: "Question before the page with an invite link, a password or an access token closes."),
            wayBack,
        ])
    }
}

/// Shows a secret once. Made for a sheet of its own or in place of the form that made the secret.
struct SecretPage: View {
    let secret: ShownSecret
    let done: () -> Void
    @State private var warning: ChangeWarning?
    /// What the answered question asked for. It happens once the question is off the screen, it would be left without its page.
    @State private var next: Next?
    @State private var isSharing = false
    @State private var isCopied = false

    private enum Next { case close, share }

    init(secret: ShownSecret, done: @escaping () -> Void) {
        self.secret = secret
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
                    Text("Carnelian was locked, so this is gone.", comment: "In place of an invite link, a password or an access token.")
                }
            }
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar { DoneButton(action: close) }
        }
        .tint(Theme.accent)
        .interactiveDismissDisabled()
        .confirmChange(item: $warning) {
            guard let next else { return }
            self.next = nil
            switch next {
            case .close: done()
            case .share: isSharing = true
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
        WorkButton(LocalizedStringResource("Copy", comment: "Button that copies an invite link, a password or an access token.")) {
            secret.copy()
            isCopied = true
            announce([Self.copied])
        }
        PlainButton(LocalizedStringResource("Share…", comment: "Button that asks before it opens the share sheet for an invite link, a password or an access token.")) {
            warning = secret.shareWarning { next = .share }
        }
        .background { ShareSheet(secret: secret, isPresented: $isSharing) }
        if isCopied { StatusLabel(Self.copied, symbol: "checkmark", tone: .positive) }
        Text("A copy stays on this device and leaves the clipboard after a minute.", comment: "Below the button 'Copy' on the page with an invite link, a password or an access token.")
            .foregroundStyle(Theme.secondaryInk)
        Notice { Text(plain: secret.kind.once) }
    }

    private func close() {
        if let question = secret.closeWarning(close: { next = .close }) { warning = question } else { done() }
    }
}

/// Not `ShareLink`: it cannot leave out the system's "Copy", and for a link it would ask the dashboard for a preview, with
/// the token in the address. Not in a SwiftUI sheet either, an iPad shows an empty one there. It wants a popover, which
/// points to the view this is the background of.
private struct ShareSheet: UIViewControllerRepresentable {
    let secret: ShownSecret
    @Binding var isPresented: Bool

    final class Coordinator { weak var sheet: UIViewController? }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    /// The page loses this view when the secret goes, and the open sheet goes with it.
    static func dismantleUIViewController(_ controller: UIViewController, coordinator: Coordinator) {
        coordinator.sheet?.dismiss(animated: false)
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        guard isPresented, controller.presentedViewController == nil else { return }
        let sheet = UIActivityViewController(activityItems: [SharedSecret(secret)], applicationActivities: nil)
        sheet.excludedActivityTypes = [.copyToPasteboard]
        sheet.completionWithItemsHandler = { [secret, $isPresented] _, isCompleted, _, _ in
            secret.shared(isCompleted: isCompleted)
            $isPresented.wrappedValue = false
        }
        sheet.popoverPresentationController?.sourceView = controller.view
        context.coordinator.sheet = sheet
        controller.present(sheet, animated: true)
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
