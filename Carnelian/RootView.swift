import NetBirdKit
import SwiftUI

/// The screen for the current phase.
struct RootView: View {
    let model: AppModel
    let connectTools: ConnectTools
    @State private var connecting = ConnectSheet()
    @State private var panel: Panel?

    private enum Panel: Identifiable {
        case servers
        /// With a server, its page is on top.
        case settings(ServerRecord?)

        var id: String {
            switch self {
            case .servers: "servers"
            case .settings(let server): "settings \(server?.id.uuidString ?? "")"
            }
        }
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            // Out here, because the content changes while a sheet is open: a lock takes it away, and the first
            // server ends the screen the sheet came from.
            .sheet(item: $connecting.current, onDismiss: connecting.dismissed) { ConnectView(model: $0) }
            .sheet(item: $panel) { panel in
                switch panel {
                case .servers:
                    ServersView(servers: model.servers.servers, current: model.phase.server, choose: choose) { connect() }
                case .settings(let server):
                    AppSettingsView(model: model, tools: connectTools, server: server) { connect(to: $0) }
                }
            }
    }

    private func connect(to server: ServerRecord? = nil) {
        panel = nil
        connecting.open(ConnectModel(app: model, tools: connectTools, server: server))
    }

    private func choose(_ server: ServerRecord) {
        panel = nil
        // Opening it again would only throw away what is on screen.
        if case .ready(let session) = model.phase, session.server.id == server.id { return }
        Task { await model.select(server) }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .locked:
            // The lock screen is in the window of the PrivacyShield. Leaving everything out here also ends the
            // views that hold data.
            Color.clear
        case .noServer:
            withSettings {
                MessageView(
                    symbol: "server.rack",
                    title: LocalizedStringResource("No servers yet", comment: "Title of the first screen while no server is saved."),
                    text: LocalizedStringResource("Carnelian manages NetBird servers that you host yourself.", comment: "Text of the first screen while no server is saved.")
                ) {
                    Button { connect() } label: {
                        Text("Add a server", comment: "Title of the first step, and the button that leads to it.")
                    }
                    .buttonStyle(FilledButtonStyle())
                }
            }
        case .storageUnreadable where model.servers.isSyncSwitchDamaged:
            MessageView(symbol: "exclamationmark.icloud", title: SyncRepair.title, text: SyncRepair.text) { SyncRepair(model: model) }
        case .storageUnreadable:
            MessageView(
                symbol: "exclamationmark.circle",
                title: LocalizedStringResource("Saved data not readable", comment: "Error title. The device's keychain did not hand out the saved servers, or one login."),
                text: LocalizedStringResource("This device did not hand out your saved servers. Nothing was deleted. If trying again does not help, restart the device.", comment: "Error advice when the device's keychain does not hand out the list of servers.")
            ) {
                Button(action: model.reload) {
                    Text("Try again", comment: "Button under an error. Repeats the request that failed.")
                }
                .buttonStyle(FilledButtonStyle())
            }
        case .chooseServer:
            withSettings {
                ServerChoiceView(servers: model.servers.servers, choose: choose) { connect() }
            }
        case .loginUnreadable(let server):
            withSettings {
                MessageView(
                    symbol: "exclamationmark.circle",
                    title: LocalizedStringResource("Saved data not readable", comment: "Error title. The device's keychain did not hand out the saved servers, or one login."),
                    text: LocalizedStringResource("This device did not hand out the login or the confirmed certificate for \(server.name.withBreakPoints). Nothing was deleted. Try again.", comment: "Error advice when the device's keychain refuses one login. The placeholder is the name of a server.")
                ) {
                    Button {
                        Task { await model.retryLogin() }
                    } label: {
                        Text("Try again", comment: "Button under an error. Repeats the request that failed.")
                    }
                    .buttonStyle(FilledButtonStyle())
                    waysOut(server)
                }
            }
        case .signedOut(let server):
            withSettings {
                MessageView(
                    symbol: "person.badge.key",
                    title: LocalizedStringResource("Not signed in", comment: "Title when this device has no login for the selected server."),
                    text: LocalizedStringResource("This device has no login for \(server.name.withBreakPoints).", comment: "The placeholder is the name of a server.")
                ) {
                    Button { connect(to: server) } label: {
                        Text("Sign in", comment: "Button that signs in to a server.")
                    }
                    .buttonStyle(FilledButtonStyle())
                    waysOut(server)
                }
            }
        case .connecting(let server):
            withSettings {
                VStack(spacing: 24) {
                    ProgressView {
                        Text(plain: LocalizedStringResource("Connecting to \(server.name.withBreakPoints)…", comment: "Next to a spinner. The placeholder is the name of a server."))
                            .foregroundStyle(Theme.ink)
                            .multilineTextAlignment(.center)
                    }
                    otherServers
                }
                .padding(24)
            }
        case .failed(let server, let error):
            withSettings {
                // Trying again does not help with an expired login.
                ErrorView(error: error, signIn: error == .unauthorized ? { connect(to: server) } : nil) {
                    Task { await model.select(server) }
                } more: {
                    // The settings accept another certificate, and nothing here may lead there in one tap.
                    if case .certificateChanged = error { otherServers } else { waysOut(server) }
                }
            }
        case .ready(let session):
            MenuView(session: session) { panel = .servers } openSettings: { panel = .settings(nil) }
                .id(session.id)
        }
    }

    /// The app settings are in reach whatever happens to a server.
    private func withSettings(@ViewBuilder _ content: () -> some View) -> some View {
        NavigationStack {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.background)
                .navigationBarTitleDisplayMode(.inline)
                .solidTopBar()
                .toolbar { SettingsButton { panel = .settings(nil) } }
        }
        .tint(Theme.accent)
    }

    @ViewBuilder private func waysOut(_ server: ServerRecord) -> some View {
        PlainButton(LocalizedStringResource("Settings of this server", comment: "Button below an error. Leads to the page where one can sign in again, rename or remove the server.")) { panel = .settings(server) }
        otherServers
    }

    private var otherServers: some View {
        PlainButton(LocalizedStringResource("Other servers", comment: "Button below an error. Opens the list of saved servers, where one can also add one.")) { panel = .servers }
    }
}

/// Which way to a server is on screen. A new one can open while the sheet of the one before is still on its way out.
@Observable final class ConnectSheet {
    /// Nil as soon as the sheet begins to go.
    var current: ConnectModel?
    @ObservationIgnored private var opened: [ConnectModel] = []

    func open(_ way: ConnectModel) {
        opened.forEach { $0.leave() }
        opened = [way]
        current = way
    }

    /// SwiftUI does not say which sheet is gone. The one on screen is not.
    func dismissed() {
        opened.filter { $0 !== current }.forEach { $0.leave() }
        opened.removeAll { $0 !== current }
    }
}

/// A symbol, a title and a text in the middle of the screen. Scrolls when the text is large.
struct MessageView<Action: View>: View {
    let symbol: String
    let title: LocalizedStringResource
    var text: LocalizedStringResource?
    @ViewBuilder var action: Action

    var body: some View {
        // Not one scroll view for both: when the text appears later and does not fit, it keeps the offset it had
        // and hides the title.
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
    }

    private var content: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            Text(plain: title)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            if let text { Text(plain: text) }
            action
                .padding(.top, 12)
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(Theme.ink)
        .padding(24)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
    }
}

extension MessageView where Action == EmptyView {
    init(symbol: String, title: LocalizedStringResource, text: LocalizedStringResource? = nil) {
        self.init(symbol: symbol, title: title, text: text) {}
    }
}
