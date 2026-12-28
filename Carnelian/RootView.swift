import NetBirdKit
import SwiftUI

/// The screen for the current phase.
struct RootView: View {
    let model: AppModel
    let connectTools: ConnectTools
    @State private var connecting = ConnectSheet()

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            // Out here, because the content changes while the sheet is open: a lock takes it away, and the first
            // server ends the screen the sheet came from.
            .sheet(item: $connecting.current, onDismiss: connecting.dismissed) { ConnectView(model: $0) }
    }

    private func connect(to server: ServerRecord? = nil) {
        connecting.open(ConnectModel(app: model, tools: connectTools, server: server))
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .locked:
            // The lock screen is in the window of the PrivacyShield. Leaving everything out here also ends the
            // views that hold data.
            Color.clear
        case .noServer:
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
            ServerChoiceView(servers: model.servers.servers) { server in
                Task { await model.select(server) }
            }
        case .loginUnreadable(let server):
            MessageView(
                symbol: "exclamationmark.circle",
                title: LocalizedStringResource("Saved data not readable", comment: "Error title. The device's keychain did not hand out the saved servers, or one login."),
                text: LocalizedStringResource("This device did not hand out the login or the confirmed certificate for \(server.name). Nothing was deleted. Try again.", comment: "Error advice when the device's keychain refuses one login. The placeholder is the name of a server.")
            ) {
                Button {
                    Task { await model.retryLogin() }
                } label: {
                    Text("Try again", comment: "Button under an error. Repeats the request that failed.")
                }
                .buttonStyle(FilledButtonStyle())
            }
        case .signedOut(let server):
            MessageView(
                symbol: "person.badge.key",
                title: LocalizedStringResource("Not signed in", comment: "Title when this device has no login for the selected server."),
                text: LocalizedStringResource("This device has no login for \(server.name).", comment: "The placeholder is the name of a server.")
            ) { signInButton(server) }
        case .connecting(let server):
            ProgressView {
                Text(plain: LocalizedStringResource("Connecting to \(server.name)…", comment: "Next to a spinner. The placeholder is the name of a server."))
                    .foregroundStyle(Theme.ink)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
        case .failed(let server, let error):
            // Trying again does not help with an expired login.
            ErrorView(error: error, signIn: error == .unauthorized ? { connect(to: server) } : nil) {
                Task { await model.select(server) }
            }
        case .ready(let session):
            MessageView(
                symbol: "checkmark.circle",
                title: LocalizedStringResource("Connected to \(session.server.name)", comment: "Title once the server answered. The placeholder is its name.")
            )
        }
    }

    private func signInButton(_ server: ServerRecord) -> some View {
        Button { connect(to: server) } label: {
            Text("Sign in", comment: "Button that signs in to a server.")
        }
        .buttonStyle(FilledButtonStyle())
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

struct ServerChoiceView: View {
    let servers: [ServerRecord]
    let choose: (ServerRecord) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Choose a server", comment: "Title above the list of saved servers.")
                    .font(.title2.bold())
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                Card {
                    ForEach(servers) { server in
                        if server != servers.first { Theme.separator.frame(height: 1) }
                        Button {
                            choose(server)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: server.name)
                                    .font(.body.weight(.medium))
                                // Two servers can have the same name.
                                Text(verbatim: server.address.origin)
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.secondaryInk)
                            }
                            .multilineTextAlignment(.leading)
                            .padding(14)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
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
