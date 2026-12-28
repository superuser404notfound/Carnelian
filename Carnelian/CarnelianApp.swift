import SwiftUI

@main
struct CarnelianApp: App {
    private let model: AppModel
    private let shield: PrivacyShield
    private let connectTools: ConnectTools

    init() {
        let credentials = LoginsWithReminders(logins: CredentialStore(), expiry: TokenExpiry())
        model = AppModel(servers: ServerListStore(credentials: credentials), credentials: credentials)
        shield = PrivacyShield(model: model)
        connectTools = ConnectTools(credentials: credentials)
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: model, connectTools: connectTools)
        }
    }
}
