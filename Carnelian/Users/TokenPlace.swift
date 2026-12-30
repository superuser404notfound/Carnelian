import Foundation
import NetBirdKit

/// Where somebody can delete an access token now, for the texts that say that one may be left behind.
enum TokenPlace {
    /// Somebody is signed in to this server and may delete their tokens here.
    case app
    case dashboard
    /// The certificate was confirmed by its fingerprint in this app. The browser on this device does not know that one and
    /// would warn, and whoever clicks the warning away could type the password for somebody else.
    case dashboardElsewhere

    init(at address: ServerAddress, app: AppModel, pins: CertificatePins) {
        if case .ready(let session) = app.phase, session.server.address == address, session.deletesOwnTokens {
            self = .app
        } else {
            self.init(browsingFrom: address, pins: pins)
        }
    }

    /// Without the app, for a login that is about to go or has gone.
    init(browsingFrom address: ServerAddress, pins: CertificatePins) {
        do {
            self = try pins.fingerprint(for: address) == nil ? .dashboard : .dashboardElsewhere
        } catch {
            // There is one, and the device does not say which.
            self = .dashboardElsewhere
        }
    }

    var text: LocalizedStringResource {
        switch self {
        case .app: LocalizedStringResource("As long as you are signed in here, you find your access tokens in Carnelian under Users, on your own page.", comment: "Where to delete an access token. 'Users' is the row in the menu, keep it in English.")
        case .dashboard: LocalizedStringResource("You can delete access tokens in the NetBird dashboard.", comment: "Where to delete an access token.")
        case .dashboardElsewhere: LocalizedStringResource("You can delete access tokens in the NetBird dashboard, on a device that already trusts the server’s certificate. The browser on this device would only warn you.", comment: "Where to delete an access token, if the user confirmed the server's certificate by its fingerprint in this app. The browser does not know that.")
        }
    }
}

extension ServerSession {
    /// The way there is the list of users, and in it the own page.
    var deletesOwnTokens: Bool {
        allows(.read, .users) && [.read, .delete].allSatisfy { allows($0, module: UserRights.tokens) }
    }
}
