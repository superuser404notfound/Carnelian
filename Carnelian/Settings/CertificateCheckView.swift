import NetBirdKit
import SwiftUI

/// Compares the confirmed certificate with the one the server shows, and asks before it trusts another one.
struct CertificateCheckView: View {
    @State private var check: CertificateCheck
    var isSheet = false
    @State private var warning: ChangeWarning?
    @Environment(\.dismiss) private var dismiss

    init(check: CertificateCheck, isSheet: Bool = false) {
        _check = State(initialValue: check)
        self.isSheet = isSheet
    }

    var body: some View {
        Page {
            Heading(LocalizedStringResource("Replaced certificate", comment: "Title of the page that compares a server's confirmed certificate with the current one."))
            Text(name: check.address.origin)
                .foregroundStyle(Theme.secondaryInk)
            switch check.state {
            case .waiting, .looking:
                Text("If you replaced the certificate of this server, you can confirm the new one here. Carnelian first asks the server which certificate it shows. No login is sent.", comment: "Text of the page for a replaced certificate.")
                lookButton(LocalizedStringResource("Look at the certificate", comment: "Button that asks the server for its current certificate."))
            case .unchanged:
                Text("The server shows a certificate that this device accepts. There is nothing to do.", comment: "Result on the page for a replaced certificate.")
            case .changed(let confirmed, let shown):
                changed(confirmed, shown)
            case .replaced:
                Text("Carnelian now accepts only the new certificate.", comment: "Result after the user confirmed a replaced certificate.")
            case .failed(let error):
                let text = ErrorText(error)
                Notice {
                    Text(plain: text.title)
                        .font(.headline)
                    Text(plain: text.advice)
                }
                lookButton(text.retryTitle)
            case .damaged:
                Notice {
                    Text("Stored certificate damaged", comment: "Error title. The fingerprint the device stored for a server cannot be used.")
                        .font(.headline)
                    Text("Carnelian cannot tell any more which certificate you confirmed. Remove this server and add it again.", comment: "Error advice below 'Stored certificate damaged'.")
                }
            case .storage:
                Notice {
                    Text("Saved data not readable", comment: "Error title. The device's keychain did not hand out the saved servers, or one login.")
                        .font(.headline)
                    Text("This device did not hand out or store the confirmed certificate. Nothing was changed. Try again.", comment: "Error advice on the page for a replaced certificate.")
                }
                lookButton(LocalizedStringResource("Try again", comment: "Button under an error. Repeats the request that failed."))
            }
        }
        .background(Theme.background)
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
        .toolbar { if isSheet { DoneButton(action: dismiss.callAsFunction) } }
        .confirmChange(item: $warning)
    }

    private func lookButton(_ title: LocalizedStringResource) -> some View {
        WorkButton(title, isWorking: check.state == .looking) { await check.look() }
    }

    @ViewBuilder private func changed(_ confirmed: String, _ shown: String) -> some View {
        Text("The server shows another certificate than the one you confirmed. Go on only if you replaced it yourself. Compare the new fingerprint with the one on your server.", comment: "Text above the old and the new fingerprint of a certificate.")
        Card {
            Detail(LocalizedStringResource("Confirmed fingerprint", comment: "Heading above the SHA-256 fingerprint of the certificate the user accepted earlier.")) { FingerprintText(confirmed) }
            RowSeparator()
            Detail(LocalizedStringResource("Fingerprint shown now", comment: "Heading above the SHA-256 fingerprint of the certificate the server presents now.")) { FingerprintText(shown) }
        }
        FingerprintCommand()
        WorkButton(LocalizedStringResource("Trust the new certificate…", comment: "Button that asks before it replaces a confirmed certificate.")) { warning = question() }
    }

    private func question() -> ChangeWarning {
        ChangeWarning(
            title: LocalizedStringResource("Trust the new certificate?", comment: "Title of a question."),
            consequence: LocalizedStringResource("Carnelian then sends your login to whoever has this certificate, and no longer accepts the old one. If you did not replace it yourself, someone may be trying to read the connection.", comment: "Text of the question before a confirmed certificate is replaced."),
            selfLockout: nil,
            actionTitle: LocalizedStringResource("Trust the new certificate", comment: "Button that replaces the confirmed certificate."),
            perform: { await check.replace() }
        )
    }
}

/// How to see the fingerprint on the server itself.
struct FingerprintCommand: View {
    var body: some View {
        Text("This command shows the fingerprint on your server. Put in the name of your certificate file:", comment: "Text above a command line for the user's own server.")
        Card {
            // On one line, because a wrapped one gets a hyphen that is not part of the command.
            ScrollView(.horizontal) {
                Text(verbatim: "openssl x509 -in server.crt -noout -fingerprint -sha256")
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(14)
            }
        }
    }
}
