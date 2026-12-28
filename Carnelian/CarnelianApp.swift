import SwiftUI

@main
struct CarnelianApp: App {
    private let model: AppModel
    private let shield: PrivacyShield

    init() {
        let credentials = CredentialStore()
        model = AppModel(servers: ServerListStore(credentials: credentials), credentials: credentials)
        shield = PrivacyShield(model: model)
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
    }
}
