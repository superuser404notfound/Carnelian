import Foundation
import NetBirdKit

/// Where an access token can be deleted, for the texts that say that one may be left behind. NetBird lets everybody delete
/// only their own and those of service users, so it matters whose it is.
enum TokenPlace: Equatable {
    /// Whose token it is, as far as the app knows.
    enum Owner: Equatable {
        /// The user of the open session.
        case sessionUser
        case user(User.ID)
        case unknown
    }

    /// Who can delete it in the browser.
    enum Reader { case you, other, either, someone }

    /// The user of the open session finds it on their own page.
    case app
    /// The dashboard would refuse it too, and nobody else can do it for them.
    case missingRight
    /// `isElsewhere`: the certificate was confirmed by its fingerprint in this app. The browser on this device does not know
    /// that one and would warn, and whoever clicks the warning away could type the password for somebody else.
    case browser(Reader, isElsewhere: Bool)

    /// `isInApp` is false for a token that this app cannot delete in its list, or only before the login goes.
    init(at address: ServerAddress, of owner: Owner, isInApp: Bool = true, app: AppModel, pins: CertificatePins) {
        // If the device does not say which certificate was confirmed, there is one.
        let isElsewhere = (try? pins.fingerprint(for: address) == nil) != true
        guard let session = app.workingSession(at: address) else {
            self = .browser(owner == .unknown ? .someone : .you, isElsewhere: isElsewhere)
            return
        }
        switch owner {
        case .unknown: self = .browser(isInApp && session.deletesOwnTokens ? .either : .someone, isElsewhere: isElsewhere)
        case .user(let id) where id != session.user.id: self = .browser(.other, isElsewhere: isElsewhere)
        // Read-only mode is a choice of this app and says nothing about the dashboard.
        case .user, .sessionUser:
            self = if !session.user.permissions.allows(.delete, UserRights.tokens) { .missingRight }
                else if isInApp, session.deletesOwnTokens { .app }
                else { .browser(.you, isElsewhere: isElsewhere) }
        }
    }

    var text: LocalizedStringResource {
        switch self {
        case .app: LocalizedStringResource("As long as you are signed in here, you find your access tokens in Carnelian under Users, on your own page.", comment: "Where to delete an access token. 'Users' is the row in the menu, keep it in English.")
        case .missingRight: LocalizedStringResource("Your role in this network does not let you delete access tokens. Somebody who manages its users can give you another role.", comment: "Where to delete an access token, if the user may not do it.")
        case .browser(let reader, let isElsewhere): LocalizedStringResource(paragraphs: [
            reader.text,
            isElsewhere ? LocalizedStringResource("Use a device that already trusts the server’s certificate. The browser on this device would only warn you.", comment: "After a sentence about the NetBird dashboard, if the user confirmed the server's certificate by its fingerprint in this app. The browser does not know that.") : nil,
        ].compactMap(\.self))
        }
    }
}

private extension TokenPlace.Reader {
    var text: LocalizedStringResource {
        switch self {
        case .you: LocalizedStringResource("You can delete access tokens in the NetBird dashboard.", comment: "Where to delete an access token.")
        case .other: LocalizedStringResource("It belongs to another user than the one Carnelian is signed in with. That user can delete it in the NetBird dashboard.", comment: "Where to delete an access token that is left on the server. 'It' is the token.")
        case .either: LocalizedStringResource("If it belongs to the user you are signed in with, you find it in Carnelian under Users, on your own page. Otherwise the user it belongs to can delete it in the NetBird dashboard, if the role of that user allows it.", comment: "Where to delete an access token that is left on the server, if the app does not know whose it is. 'It' is the token. 'Users' is the row in the menu, keep it in English.")
        case .someone: LocalizedStringResource("The user it belongs to can delete it in the NetBird dashboard, if the role of that user allows it.", comment: "Where to delete an access token that is left on the server. 'It' is the token.")
        }
    }
}

extension AppModel {
    /// The open session of this server, unless the server has refused its login the last time.
    func workingSession(at address: ServerAddress) -> ServerSession? {
        guard case .ready(let session) = phase, session.server.address == address, !session.reads.isRefused else { return nil }
        return session
    }
}

extension ServerSession {
    /// The way there is the list of users, and in it the own page.
    var deletesOwnTokens: Bool {
        allows(.read, .users) && [.read, .delete].allSatisfy { allows($0, module: UserRights.tokens) }
    }
}
