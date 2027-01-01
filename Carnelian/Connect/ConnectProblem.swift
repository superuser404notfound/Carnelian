import NetBirdKit
import SwiftUI

/// What the screens say about a problem on the way to a server.
struct ConnectProblemText {
    let title: LocalizedStringResource
    var advice: LocalizedStringResource?
    /// The server's own words, already in quotes.
    var quote: String?

    /// `place` is where a token that is left behind can be deleted.
    init(_ problem: ConnectModel.Problem, place: TokenPlace) {
        switch problem {
        case .noPasscode:
            title = LocalizedStringResource("This device has no passcode", comment: "Error title. The app stores logins only on a device with a passcode.")
            advice = LocalizedStringResource("Carnelian keeps server logins only on a device with a passcode. Set one in the Settings app, then come back.", comment: "Error advice below 'This device has no passcode'.")
        case .address(.empty):
            title = LocalizedStringResource("Enter the address of your server", comment: "Error title. The address field is empty.")
        case .address(.notHTTPS):
            title = LocalizedStringResource("Only HTTPS is possible", comment: "Error title. The user typed an address with http.")
            advice = LocalizedStringResource("Carnelian never sends a login without encryption. Leave out http:// or write https:// instead.", comment: "Error advice for an address that starts with http://.")
        case .address(.invalid):
            title = LocalizedStringResource("This is not a server address", comment: "Error title. The typed address cannot be read.")
            advice = LocalizedStringResource("Write it like \("netbird.example.com".withBreakPoints) or \("192.168.1.10:8443".withBreakPoints).", comment: "Error advice for an address that cannot be read. The placeholders are examples, netbird.example.com and 192.168.1.10:8443.")
        case .setupRequired:
            title = LocalizedStringResource("This server is not set up yet", comment: "Error title. The NetBird server has no first user yet.")
            advice = LocalizedStringResource("Finish the setup in the web dashboard, then come back.", comment: "Error advice for a NetBird server without a first user.")
        case .alreadyListed:
            title = LocalizedStringResource("This server is already in your list", comment: "Notice when the user adds a server a second time. A button to open it follows.")
        case .storage:
            title = LocalizedStringResource("Saved data not readable", comment: "Error title. The device's keychain did not hand out the saved servers, or one login.")
            advice = LocalizedStringResource("This device did not hand out your saved servers or the confirmed certificate. Nothing was deleted. Try again.", comment: "Error advice when the device's keychain refuses to read the list of servers or a confirmed certificate. 'Hand out' means: the protected storage of this device, the keychain, did not give it to the app. Nothing goes to other people.")
        case .certificateDamaged:
            title = DamagedCertificate.title
            advice = DamagedCertificate.advice
        case .serviceUserToken:
            title = LocalizedStringResource("This token cannot be used here", comment: "Error title. The server knows the pasted access token but does not say whose it is.")
            advice = LocalizedStringResource("The server does not say which user it belongs to. This may be the token of a service user. Carnelian needs the token of a normal user.", comment: "Error advice below 'This token cannot be used here'. A service user is a NetBird user for programs.")
        case .notAToken:
            title = LocalizedStringResource("This is not an access token", comment: "Error title. The token field is empty or holds something else.")
            advice = LocalizedStringResource("A token has no spaces and no special characters. Copy it again.", comment: "Error advice for something that cannot be an access token.")
        case .api(let error):
            let text = ErrorText(error)
            title = text.title
            advice = text.advice
            quote = text.quote
        case .browser(let error):
            switch error {
            case .timedOut:
                title = LocalizedStringResource("The sign-in took too long", comment: "Error title. The user did not finish on the login page.")
                advice = LocalizedStringResource("You have five minutes to finish signing in. Try again.", comment: "Error advice below 'The sign-in took too long'. The login page in the browser was open, but nobody finished signing in there within five minutes.")
            case .lockedTooLong:
                title = LocalizedStringResource("The app was locked for too long", comment: "Error title. The app was locked while a browser login was not finished yet.")
                advice = LocalizedStringResource("Carnelian keeps an unfinished login for five minutes at most while it is locked. This one was thrown away, so sign in again.", comment: "Error advice after the app dropped an unfinished browser login.")
            case .portsInUse:
                title = LocalizedStringResource("The browser cannot return to the app", comment: "Error title. The browser returns to the app through a network port on this device, and the app did not get one.")
                advice = LocalizedStringResource("Another app uses the ports 53000 and 54000 on this device. Close other apps and try again, or use an access token.", comment: "Error advice when both ports are in use.")
            case .portNotOpened(let code):
                title = LocalizedStringResource("The browser cannot return to the app", comment: "Error title. The browser returns to the app through a network port on this device, and the app did not get one.")
                advice = LocalizedStringResource("Carnelian could not open the port that the browser needs for the way back. This device reports error \(Int(code)). Try again, or use an access token.", comment: "Error advice below 'The browser cannot return to the app'. After the login the browser sends its answer to a network port of the app on this device. The number is an error number of iOS, such as 1 or 24, and helps to find the cause.")
            case .notOffered:
                title = LocalizedStringResource("No login page", comment: "Error title. The server has no login page the app can use.")
                advice = LocalizedStringResource("This server offers no login page at this address. Use an access token.", comment: "Error advice when the server has no login page the app can use.")
            case .refused(let message):
                title = LocalizedStringResource("The server refused the login", comment: "Error title. The login page said no. The server's own message follows.")
                quote = ErrorText(.rejected(message: message)).quote
            case .failed, .cancelled, .connection:
                title = LocalizedStringResource("The sign-in did not finish", comment: "Error title. The browser did not come back to the app as expected.")
                advice = LocalizedStringResource("Try again, or use an access token.", comment: "Error advice after a browser login that did not finish.")
            }
        case .token(.daysOutOfRange):
            title = LocalizedStringResource("Enter 1 to 365 days", comment: "Error title. Access tokens and setup keys can last 1 to 365 days.")
        case .token(.refused(let error)):
            title = LocalizedStringResource("No access token was created", comment: "Error title after a browser login. The step to paste a token follows.")
            advice = LocalizedStringResource("Signing in worked, but creating an access token did not. You can paste one instead.", comment: "Error advice when the server did not create an access token for the app.")
            quote = ErrorText(error).quote
        case .token(.mayExist(let name)):
            title = LocalizedStringResource("Result unknown", comment: "Error title. A change was sent, but no answer came back.")
            advice = LocalizedStringResource(paragraphs: [
                LocalizedStringResource("No answer came back. There may be a token named “\(name)” on the server now. Delete it before you try again.", comment: "Error advice after a lost answer. The placeholder is the name of an access token."),
                place.text,
            ])
        case .token(.tooLate(let name)):
            title = LocalizedStringResource("That took too long", comment: "Error title. A confirmed change took too long, so the app sent nothing more of it. 'That' is the change, or the access token that should be made after a login. A short form like 'Took too long' is fine.")
            advice = LocalizedStringResource(paragraphs: [
                LocalizedStringResource("The server created a token named “\(name)”, but 45 seconds were over before Carnelian could use it. Delete it before you try again.", comment: "Error advice below 'That took too long', after a browser login. The placeholder is the name of an access token. 'It' is this access token. Carnelian stops 45 seconds after the login."),
                place.text,
            ])
        case .token(.leftBehind(let name)):
            title = LocalizedStringResource("The new access token did not work", comment: "Error title after a browser login.")
            advice = LocalizedStringResource(paragraphs: [
                LocalizedStringResource("The token named “\(name)” is still on the server. Delete it before you try again.", comment: "Error advice when the app could not delete an access token it created. The placeholder is its name."),
                place.text,
            ])
        case .notSaved(let leftover):
            title = LocalizedStringResource("The login was not saved", comment: "Error title. The server accepted the login, but the device did not store it.")
            advice = if let leftover {
                LocalizedStringResource(paragraphs: [
                    LocalizedStringResource("The token named “\(leftover)” is still on the server. Delete it before you try again.", comment: "Error advice when the app could not delete an access token it created. The placeholder is its name."),
                    place.text,
                ])
            } else {
                LocalizedStringResource("This device did not store it. Try again.", comment: "Error advice. 'It' can be a login, the new name of a server or the switch for read-only mode, the title above says which. If these have different genders, use a neutral form such as 'This was not stored on this device.'")
            }
        case .serverGone(let leftover):
            title = LocalizedStringResource("This server is no longer in your list", comment: "Error title. The user signs in to a saved server, but it was removed or got another address in the meantime.")
            advice = if let leftover {
                LocalizedStringResource(paragraphs: [
                    LocalizedStringResource("It was removed or has another address now, so nothing was saved. The token named “\(leftover)” is still on the server. It should be deleted.", comment: "Error advice below 'This server is no longer in your list'. The placeholder is the name of an access token."),
                    place.text,
                ])
            } else {
                LocalizedStringResource("It was removed or has another address now, so nothing was saved.", comment: "Error advice below 'This server is no longer in your list'. 'It' is the server.")
            }
        case .notListed:
            title = LocalizedStringResource("The server is not in your list yet", comment: "Error title. The login was stored, but not the entry in the list of servers.")
            advice = LocalizedStringResource("Your login is saved. Only the entry in the list is missing. Try again, you do not have to sign in once more.", comment: "Error advice below 'The server is not in your list yet'.")
        }
    }
}

/// The entry with the confirmed certificate of a server cannot be used.
enum DamagedCertificate {
    static let title = LocalizedStringResource("Stored certificate damaged", comment: "Error title. The fingerprint the device stored for a server cannot be used.")
    static let advice = LocalizedStringResource("Carnelian cannot tell any more which certificate you confirmed. Remove this server and add it again.", comment: "Error advice below 'Stored certificate damaged'.")
}

/// The warning at the top of a page with a certificate that is not simply a new one. Nil for a first visit.
struct CertificateWarningText {
    let title, advice: LocalizedStringResource

    init?(_ step: ConnectModel.Step) {
        switch step {
        case .certificate(_, .justChanged(let isTrusted)):
            title = LocalizedStringResource("The certificate has just changed", comment: "Warning title. The server shows another certificate than the one the user confirmed a moment ago.")
            advice = isTrusted
                ? LocalizedStringResource("This is not the one you confirmed a moment ago, but this device trusts it by itself. Go on only if you replaced it yourself.", comment: "Warning below 'The certificate has just changed', when iOS trusts the new one. Its details follow.")
                : LocalizedStringResource("This is not the one you confirmed a moment ago. Someone may be trying to read the connection. Go on only if you replaced it yourself, and compare the fingerprint again.", comment: "Warning below 'The certificate has just changed'. The details of the new certificate follow.")
        case .certificate(_, .noLongerTrusted), .certificateHelp(wasTrusted: true):
            title = LocalizedStringResource("This device no longer trusts this server", comment: "Warning title. iOS accepted the server's certificate until now and does not any more.")
            advice = LocalizedStringResource("Until now it trusted the certificate by itself. It may have expired or been replaced, or someone may be trying to read the connection. Go on only if you know the reason.", comment: "Warning below 'This device no longer trusts this server'.")
        default:
            return nil
        }
    }
}

struct ConnectProblemView: View {
    private let text: ConnectProblemText

    init(_ problem: ConnectModel.Problem, place: TokenPlace) { text = ConnectProblemText(problem, place: place) }

    var body: some View {
        Notice {
            Text(plain: text.title)
                .font(.headline)
            if let advice = text.advice { Text(plain: advice) }
            if let quote = text.quote { Text(verbatim: quote) }
        }
    }
}

/// Something the user should not overlook, with a warning symbol.
struct Notice<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Side by side, the symbol would squeeze the text into a narrow column at large sizes.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
        layout {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.accent)
                .accessibilityLabel(Text("Warning", comment: "VoiceOver label of the warning symbol in a confirmation."))
            VStack(alignment: .leading, spacing: 4) { content }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.soft, in: .rect(cornerRadius: Theme.cardRadius))
        .accessibilityElement(children: .combine)
    }
}
