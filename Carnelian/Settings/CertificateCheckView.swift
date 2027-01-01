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
            case .changed(let confirmed, let shown, let isTrusted):
                changed(confirmed, shown, isTrusted)
            case .replaced(isTrusted: false):
                Text("Carnelian now accepts only the new certificate.", comment: "Result after the user confirmed a replaced certificate.")
            case .replaced(isTrusted: true):
                Text("Carnelian now accepts every certificate that this device trusts for this address.", comment: "Result after the user confirmed a replaced certificate that iOS trusts by itself.")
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
                    Text(plain: DamagedCertificate.title)
                        .font(.headline)
                    Text(plain: DamagedCertificate.advice)
                }
            case .storage:
                Notice {
                    Text("Saved data not readable", comment: "Error title. The device's keychain did not hand out the saved servers, or one login.")
                        .font(.headline)
                    Text("This device did not hand out or store the confirmed certificate. Nothing was changed. Try again.", comment: "Error advice on the page for a replaced certificate. 'Hand out' means: the protected storage of this device, the keychain, did not give it to the app. Nothing goes to other people.")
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

    @ViewBuilder private func changed(_ confirmed: String, _ shown: String, _ isTrusted: Bool) -> some View {
        Text("The server shows another certificate than the one you confirmed. Go on only if you replaced it yourself. Compare the new fingerprint with the one on your server.", comment: "Text above the old and the new fingerprint of a certificate.")
        if isTrusted {
            Text("This device trusts the new certificate by itself, like that of a website. If you accept it, Carnelian forgets the old fingerprint and does not ask again when the certificate is renewed.", comment: "Below the text about a replaced certificate, when iOS trusts the new one.")
        }
        Card {
            Detail(LocalizedStringResource("Confirmed fingerprint", comment: "Heading above the SHA-256 fingerprint of the certificate the user accepted earlier.")) { FingerprintText(confirmed) }
            RowSeparator()
            Detail(LocalizedStringResource("Fingerprint shown now", comment: "Heading above the SHA-256 fingerprint of the certificate the server presents now.")) { FingerprintText(shown) }
        }
        FingerprintCommand()
        WorkButton(LocalizedStringResource("Trust the new certificate…", comment: "Button that asks before it replaces a confirmed certificate.")) { warning = question(isTrusted) }
    }

    private func question(_ isTrusted: Bool) -> ChangeWarning {
        ChangeWarning(
            title: LocalizedStringResource("Trust the new certificate?", comment: "Title of a question."),
            consequence: isTrusted
                ? LocalizedStringResource("Carnelian then sends your login to every server at this address that this device trusts. If you did not replace the certificate yourself, someone may be trying to read the connection.", comment: "Text of the question before a confirmed certificate is replaced by one that iOS trusts by itself.")
                : LocalizedStringResource("Carnelian then sends your login to whoever has this certificate, and no longer accepts the old one. If you did not replace it yourself, someone may be trying to read the connection.", comment: "Text of the question before a confirmed certificate is replaced."),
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
