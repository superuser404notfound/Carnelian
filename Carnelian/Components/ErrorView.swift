import NetBirdKit
import SwiftUI

/// What a screen says about an `APIError`.
struct ErrorText {
    let title: LocalizedStringResource
    let advice: LocalizedStringResource
    var symbol = "exclamationmark.circle"
    var retryTitle = LocalizedStringResource("Try again", comment: "Button under an error. Repeats the request that failed.")
    /// The server's own words, already in quotes. The server controls them, so show them verbatim.
    var quote: String?
    var fingerprints: (confirmed: String, shown: String)?

    init(_ error: APIError) {
        switch error {
        case .unreachable:
            title = LocalizedStringResource("Server not reachable", comment: "Error title. No answer from the server.")
            advice = LocalizedStringResource("Check the address and whether this device needs the VPN to reach the server.", comment: "Error advice when the server does not answer.")
            symbol = "wifi.exclamationmark"
        case .certificateRejected:
            title = LocalizedStringResource("Certificate not accepted", comment: "Error title. The device does not trust the server's TLS certificate.")
            advice = LocalizedStringResource("This device did not accept the server’s certificate, so no connection was made. It may be self-signed, expired or issued for another name.", comment: "Error advice for a TLS certificate the device does not trust.")
            symbol = "lock.slash"
        case .certificateChanged(let old, let new):
            title = LocalizedStringResource("Certificate warning", comment: "Error title. The server's TLS certificate differs from the one the user confirmed earlier.")
            advice = LocalizedStringResource("This is not the certificate you confirmed. Someone may be trying to read the connection. Do not continue unless you know it was replaced. If you replaced it yourself, confirm the new one in the settings of this server in the app.", comment: "Warning text under the changed certificate title.")
            symbol = "exclamationmark.triangle.fill"
            fingerprints = (old, new)
        case .unauthorized:
            title = LocalizedStringResource("Login not accepted", comment: "Error title. The server refused the access token that the app has saved. The saved login is an access token, so words like 'access data' fit better than the act of signing in.")
            advice = LocalizedStringResource("The server did not accept this login. It may have expired or been revoked. Check it in the NetBird dashboard.", comment: "Error advice for a refused access token. The app keeps the login, so do not say it was removed.")
            symbol = "person.badge.key"
        case .clientCertificateRequired:
            title = LocalizedStringResource("Server closed the connection", comment: "Error title. The server, or something in front of it, wants a certificate from the device (mutual TLS).")
            advice = LocalizedStringResource("The server, or a proxy in front of it, asked this device for a certificate of its own. Carnelian has none. This says nothing about your login.", comment: "Error advice when a server asks the device for a client certificate.")
            symbol = "lock.slash"
        case .forbidden:
            title = LocalizedStringResource("Not permitted", comment: "Error title. The user's role does not allow this.")
            advice = LocalizedStringResource("Your NetBird user is not allowed to do this. Ask an Admin of your network.", comment: "Error advice for a missing permission. 'Admin' is a role, write it like the label of the role.")
            symbol = "hand.raised"
        case .notFound:
            title = LocalizedStringResource("Not found", comment: "Error title. The entry does not exist on the server.")
            advice = LocalizedStringResource("The server has no such entry. It may have been deleted. Go back and load the list again.", comment: "Error advice for a missing entry.")
            symbol = "questionmark.circle"
        case .unsupportedByServer:
            title = LocalizedStringResource("Not supported by this server", comment: "Error title. The server's NetBird version lacks this function.")
            advice = LocalizedStringResource("This server version cannot do this. Update NetBird on the server, or use the web dashboard.", comment: "Error advice for a function the server does not have.")
        case .rejected(let message):
            title = LocalizedStringResource("The server refused this", comment: "Error title. The server rejected the request.")
            advice = LocalizedStringResource("Check what you entered and try again.", comment: "Error advice for a rejected request. The server's own message may follow below.")
            quote = Self.quoted(message)
        case .serverFailure(let status):
            title = LocalizedStringResource("Server error", comment: "Error title. The server failed.")
            advice = LocalizedStringResource("The server answered with an error, status \(status). Try again later, or check the server’s logs.", comment: "Error advice. The number is an HTTP status code such as 502.")
        case .unexpectedResponse:
            title = LocalizedStringResource("Unexpected answer", comment: "Error title. The answer could not be read.")
            advice = LocalizedStringResource("This is not an answer NetBird would send. A proxy or a sign-in page may be in the way. Check the address.", comment: "Error advice for an unreadable answer.")
        case .redirectRefused:
            title = LocalizedStringResource("Redirect refused", comment: "Error title. The server redirected to another address.")
            advice = LocalizedStringResource("The server pointed to another address, and the app does not follow that. Enter the address the server really uses.", comment: "Error advice for a refused redirect.")
        case .readOnly:
            title = LocalizedStringResource("Read-only mode is on", comment: "Error title. The user switched this server to read-only in the app.")
            advice = LocalizedStringResource("Nothing was changed. To make changes, turn off read-only mode for this server in the app settings.", comment: "Error advice for read-only mode.")
            symbol = "lock"
        case .outcomeUnknown:
            title = LocalizedStringResource("Result unknown", comment: "Error title. A change was sent, but no answer came back.")
            advice = LocalizedStringResource("The connection dropped while saving. This is what the server has now.", comment: "Error advice after a lost answer to a change. The current data is shown with it.")
            symbol = "questionmark.circle"
            retryTitle = LocalizedStringResource("Reload", comment: "Button under an error. Loads the current data again, never repeats a change.")
        case .deadlinePassed:
            title = LocalizedStringResource("That took too long", comment: "Error title. A confirmed change took too long, so the app sent nothing more of it. 'That' is the change, or the access token that should be made after a login. A short form like 'Took too long' is fine.")
            advice = LocalizedStringResource("Carnelian sends a change only within 45 seconds after you confirm it. The 45 seconds were over, so Carnelian sent nothing more.", comment: "Error advice below 'That took too long', for example because the app was in the background.")
            symbol = "clock"
        }
    }

    private static func quoted(_ message: String) -> String? {
        var message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return nil }
        // A broken or hostile server must not bury the retry button.
        if message.count > 500 { message = message.prefix(500) + "…" }
        return String(localized: "“\(message)”", comment: "Quotation marks around a message from the server.")
    }
}

/// An error in place of a screen's content.
struct ErrorView<More: View>: View {
    private let text: ErrorText
    private let advice: LocalizedStringResource
    private let signIn: (() -> Void)?
    private let retry: () -> Void
    private let more: More

    /// With `signIn`, that is the main button and trying again the quiet one. `more` stands below the buttons.
    init(
        error: APIError,
        advice: LocalizedStringResource? = nil,
        signIn: (() -> Void)? = nil,
        retry: @escaping () -> Void,
        @ViewBuilder more: () -> More
    ) {
        text = ErrorText(error)
        self.advice = advice ?? text.advice
        self.signIn = signIn
        self.retry = retry
        self.more = more()
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 12) {
                    Image(systemName: text.symbol)
                        .font(.largeTitle)
                        .foregroundStyle(Theme.accent)
                        .accessibilityHidden(true)
                    Text(plain: text.title)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(plain: advice)
                }
                if let quote = text.quote {
                    Card {
                        Text(verbatim: quote)
                            .multilineTextAlignment(.leading)
                            .padding(14)
                    }
                }
                if let fingerprints = text.fingerprints {
                    Card {
                        fingerprint(
                            LocalizedStringResource("Confirmed fingerprint", comment: "Heading above the SHA-256 fingerprint of the certificate the user accepted earlier."),
                            fingerprints.confirmed
                        )
                        Theme.separator.frame(height: 1)
                        fingerprint(
                            LocalizedStringResource("Fingerprint shown now", comment: "Heading above the SHA-256 fingerprint of the certificate the server presents now."),
                            fingerprints.shown
                        )
                    }
                    .multilineTextAlignment(.leading)
                }
                if let signIn {
                    Button(action: signIn) {
                        Text("Sign in", comment: "Button that signs in to a server.")
                    }
                    .buttonStyle(FilledButtonStyle())
                    .padding(.top, 8)
                    PlainButton(text.retryTitle, action: retry)
                } else {
                    Button(action: retry) {
                        Text(plain: text.retryTitle)
                    }
                    .buttonStyle(FilledButtonStyle())
                    .padding(.top, 8)
                }
                more
            }
            .multilineTextAlignment(.center)
            .foregroundStyle(Theme.ink)
            .padding(24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func fingerprint(_ heading: LocalizedStringResource, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(plain: heading)
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
            FingerprintText(value)
        }
        .padding(14)
        .accessibilityElement(children: .combine)
    }
}

extension ErrorView where More == EmptyView {
    init(error: APIError, signIn: (() -> Void)? = nil, retry: @escaping () -> Void) {
        self.init(error: error, signIn: signIn, retry: retry) {}
    }
}

struct FingerprintText: View {
    let value: String

    init(_ value: String) { self.value = value }

    var body: some View {
        // Without a break point after each colon the lines split in the middle of a byte.
        Text(verbatim: value.replacingOccurrences(of: ":", with: ":\u{200B}"))
            .font(.footnote.monospaced())
    }
}

extension APIError {
    /// A change was not sent or not allowed, and what the page shows may be the reason: the entry is gone, is another one by
    /// now, or the user of the app has fewer rights.
    var meansAnOldPage: Bool { self == .forbidden || self == .notFound || self == .unexpectedResponse }
}

private struct ErrorViewSample: View {
    var error = APIError.rejected(message: "peer name is already taken")

    var body: some View {
        ErrorView(error: error) {}
            .background(Theme.background)
    }
}

#Preview("Light") { ErrorViewSample() }
#Preview("Dark") { ErrorViewSample(error: .certificateChanged(old: "AB:CD:EF", new: "12:34:56")).preferredColorScheme(.dark) }
#Preview("Largest text") { ErrorViewSample().dynamicTypeSize(.accessibility5) }
