import NetBirdKit
import SwiftUI

/// The screen for the current phase.
struct RootView: View {
    let model: AppModel

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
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
            )
        case .storageUnreadable:
            MessageView(
                symbol: "exclamationmark.circle",
                title: LocalizedStringResource("Saved data not readable", comment: "Error title. The device's keychain did not hand out the saved servers or a login."),
                text: LocalizedStringResource("This device did not hand out your saved servers or logins. Nothing was deleted. If trying again does not help, restart the device.", comment: "Error advice when the device's keychain cannot be read.")
            ) {
                Button(action: model.reload) {
                    Text("Try again", comment: "Button under an error. Repeats the request that failed.")
                }
                .buttonStyle(FilledButtonStyle())
            }
        case .signedOut(let server):
            MessageView(
                symbol: "person.badge.key",
                title: LocalizedStringResource("Not signed in", comment: "Title when this device has no login for the selected server."),
                text: LocalizedStringResource("This device has no login for \(server.name).", comment: "The placeholder is the name of a server.")
            )
        case .connecting(let server):
            ProgressView {
                Text(plain: LocalizedStringResource("Connecting to \(server.name)…", comment: "Next to a spinner. The placeholder is the name of a server."))
                    .foregroundStyle(Theme.ink)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
        case .failed(let server, let error):
            ErrorView(error: error) {
                Task { await model.select(server) }
            }
        case .ready(let session):
            MessageView(
                symbol: "checkmark.circle",
                title: LocalizedStringResource("Connected to \(session.server.name)", comment: "Title once the server answered. The placeholder is its name.")
            )
        }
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
