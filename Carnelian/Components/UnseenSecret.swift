import NetBirdKit
import SwiftUI

/// A secret that went before anybody had it, with nothing secret in here. The list says so until the entry is gone or renewed.
struct UnseenSecret: Identifiable, Equatable {
    /// Of the token, the setup key, the invite or the user it belongs to.
    let id: String
    let name: String
    let kind: ShownSecret.Kind
    /// Whose page has the list of tokens. Nil for everything else.
    var tokenOwner: User.ID?
    /// The copy was gone from the clipboard by then.
    var wasCopied = false

    static let title = LocalizedStringResource("A page closed by itself", comment: "Title of a notice. The page showed something only once, and the user had not taken it yet.")

    func sentences(in session: ServerSession) -> [LocalizedStringResource] {
        let what = switch kind {
        case .inviteLink: LocalizedStringResource("It showed the invite link for \(name.withBreakPoints).", comment: "Below 'A page closed by itself'. The placeholder is an email address.")
        case .password: LocalizedStringResource("It showed the password of \(name.withBreakPoints).", comment: "Below 'A page closed by itself'. The placeholder is an email address.")
        case .accessToken: LocalizedStringResource("It showed the access token “\(name.withBreakPoints)”.", comment: "Below 'A page closed by itself'. The placeholder is the name of the token.")
        case .setupKey: LocalizedStringResource("It showed the setup key “\(name.withBreakPoints)”.", comment: "Below 'A page closed by itself'. The placeholder is the name of the setup key.")
        }
        return [what, kind.closeText(wasCopied: wasCopied, wayBack: kind.wayBack(in: session))]
    }
}

struct UnseenNotices: View {
    let unseen: [UnseenSecret]
    let session: ServerSession

    var body: some View {
        ForEach(unseen) { ReportNotice(title: UnseenSecret.title, sentences: $0.sentences(in: session)) }
    }
}
