import NetBirdKit
import SwiftUI

struct ServerSettingsView: View {
    @State private var model: ServerSettingsModel
    let connect: (ServerRecord?) -> Void
    @FocusState private var isNaming: Bool
    @Environment(\.dismiss) private var dismiss

    init(model: ServerSettingsModel, connect: @escaping (ServerRecord?) -> Void) {
        _model = State(initialValue: model)
        self.connect = connect
    }

    var body: some View {
        Page(spacing: 24) {
            if let server = model.server {
                VStack(alignment: .leading, spacing: 4) {
                    Text(name: server.name)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(name: server.address.origin)
                        .foregroundStyle(Theme.secondaryInk)
                }
                if let problem = model.problem { ServerProblemView(problem: problem) }
                if model.mayHaveOldToken { oldToken }
                name
                readOnly
                login(server)
                if model.hasConfirmedCertificate { certificate }
                ActionRow(LocalizedStringResource("Remove this server", comment: "Button that asks before it removes a server from the list. 'Remove' takes the server off the list in the app. The NetBird server itself is not deleted.")) { Task { await model.askToRemove() } }
                    .background(Theme.card, in: .rect(cornerRadius: Theme.cardRadius))
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
        .confirmChange(item: $model.question)
        .task { await model.followLogin() }
        // Leaving while the question is still on screen would leave it without its page.
        .onChange(of: model.server == nil && model.question == nil) { if model.server == nil { dismiss() } }
        .onChange(of: model.problem) {
            guard let problem = model.problem else { return }
            // The next question says it already.
            if case .tokenLeft = problem { return }
            let text = ServerProblemView.text(problem)
            AccessibilityNotification.Announcement([text.title, text.advice].map { String(localized: $0) }.joined(separator: " ")).post()
        }
    }

    private var oldToken: some View {
        VStack(spacing: 8) {
            Notice {
                Text(plain: ConnectView.oldTokenNotice(model.oldTokenPlace))
            }
            PlainButton(LocalizedStringResource("Do not show this again", comment: "Button below the notice about an older access token in the settings of a server."), action: model.confirmOldTokenNotice)
        }
    }

    private var name: some View {
        VStack(alignment: .leading, spacing: 8) {
            Field(LocalizedStringResource("Name", comment: "Label of the field with the name of a server, a peer, a group, a policy, a setup key, a service user or an access token. The name of a person has a text of its own.")) {
                TextField(text: $model.name) {
                    Text("Name", comment: "Label of the field with the name of a server, a peer, a group, a policy, a setup key, a service user or an access token. The name of a person has a text of its own.")
                }
                .focused($isNaming)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit(model.rename)
            }
            if model.canRename {
                PlainButton(LocalizedStringResource("Save the name", comment: "Button below the field with a server's name.")) {
                    model.rename()
                    isNaming = false
                }
            }
        }
    }

    private var readOnly: some View {
        SettingsSection(
            title: LocalizedStringResource("Changes", comment: "Heading above the read-only switch of a server. A noun in the plural: whether the app may change something on the server."),
            note: LocalizedStringResource("When this is on, Carnelian changes nothing in this network and only shows it. This applies to this device. Signing in, signing out and removing the server can still create or delete the app’s own access token.", comment: "Note below the switch 'Read-only mode'. The first 'this' is the switch, 'it' is the network. 'This device' is the iPhone or iPad, other devices have a switch of their own.")
        ) {
            Card {
                Toggle(isOn: $model.isReadOnly) {
                    Text("Read-only mode", comment: "Name of the switch that keeps the app from changing anything on a server, and the note in the menu while it is on.")
                }
                .padding(14)
            }
        }
    }

    private func login(_ server: ServerRecord) -> some View {
        SettingsSection(title: LocalizedStringResource("Login", comment: "Heading above the state of the login that is saved for a server. The saved login is an access token, so words like 'access data' fit better than the act of signing in.")) {
            Card {
                switch model.login {
                case nil:
                    RowLabel { ProgressView() }
                case .signedOut?:
                    RowLabel { Text("Not signed in", comment: "Title when this device has no login for the selected server.") }
                    RowSeparator()
                    ActionRow(LocalizedStringResource("Sign in", comment: "Button that signs in to a server.")) { connect(server) }
                case .unreadable?:
                    RowLabel { Text("This device does not hand out the login at the moment.", comment: "State of a login that the keychain does not give to the app. 'Hand out' means: the protected storage of this device, the keychain, did not give it to the app. Nothing goes to other people.") }
                    signedInActions(server)
                case .signedIn(let isOwnToken, let expiresAt)?:
                    RowLabel {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(plain: Self.expiry(expiresAt))
                            Group {
                                if isOwnToken {
                                    Text("With an access token that Carnelian made for itself.", comment: "Below the expiry date of a login.")
                                } else {
                                    Text("With an access token that you pasted.", comment: "Below the expiry date of a login.")
                                }
                            }
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondaryInk)
                            reminder
                        }
                    }
                    if model.reminder == .offered {
                        RowSeparator()
                        ActionRow(LocalizedStringResource("Remind me before it expires", comment: "Button that turns on reminders for a login.")) { Task { await model.remind() } }
                    }
                    signedInActions(server)
                }
            }
        }
    }

    @ViewBuilder private var reminder: some View {
        Group {
            switch model.reminder {
            case .scheduled: Text("You will get a reminder in time.", comment: "Text after the reminders were set.")
            case .refused: Text("Notifications are off for Carnelian, so there is no reminder. You can allow them in the Settings app.", comment: "Text after the user did not allow notifications.")
            case .none, .offered: EmptyView()
            }
        }
        .font(.subheadline)
        .foregroundStyle(Theme.secondaryInk)
    }

    private static func expiry(_ date: Date?) -> LocalizedStringResource {
        guard let date else { return LocalizedStringResource("Carnelian does not know when this login expires, so it cannot remind you.", comment: "Text of the last step without an expiry date.") }
        let text = date.formatted(.dateTime.day().month(.wide).year())
        return date > .now
            ? LocalizedStringResource("This login expires on \(text).", comment: "The placeholder is a date.")
            : LocalizedStringResource("This login expired on \(text).", comment: "The placeholder is a date in the past.")
    }

    @ViewBuilder private func signedInActions(_ server: ServerRecord) -> some View {
        RowSeparator()
        ActionRow(LocalizedStringResource("Sign in again", comment: "Button that replaces the login for a server with a new one.")) { connect(server) }
        RowSeparator()
        ActionRow(LocalizedStringResource("Sign out", comment: "Button that deletes the login for a server on this device.")) { model.question = model.signOutWarning() }
    }

    private var certificate: some View {
        SettingsSection(title: LocalizedStringResource("Certificate", comment: "Heading above the row that leads to a server's confirmed TLS certificate.")) {
            Card {
                NavigationLink {
                    CertificateCheckView(check: model.certificateCheck())
                } label: {
                    NavigationRow(title: Text("Check for a replaced certificate", comment: "Row in the settings of a server. Leads to a page that compares the confirmed certificate with the current one."))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct ServerProblemView: View {
    let problem: ServerSettingsModel.Problem

    var body: some View {
        let text = Self.text(problem)
        Notice {
            Text(plain: text.title)
                .font(.headline)
            Text(plain: text.advice)
        }
    }

    static func text(_ problem: ServerSettingsModel.Problem) -> (title: LocalizedStringResource, advice: LocalizedStringResource) {
        switch problem {
        case .notRenamed:
            (LocalizedStringResource("The name was not saved", comment: "Error title after renaming a server."), tryAgain)
        case .readOnlyNotChanged:
            (LocalizedStringResource("Read-only mode was not changed", comment: "Error title. The keychain did not store the switch."), tryAgain)
        case .notRemoved:
            (
                LocalizedStringResource("The server was not removed", comment: "Error title. The server is still in the list."),
                LocalizedStringResource("This device did not delete everything. Try again.", comment: "Error advice after removing a server failed.")
            )
        case .tokenLeft(let reason):
            (
                LocalizedStringResource("The server was not removed", comment: "Error title. The server is still in the list."),
                LocalizedStringResource(paragraphs: [
                    Self.reason(reason),
                    LocalizedStringResource("Try again. If that does not help, Carnelian asks whether to remove the server and keep the token.", comment: "Error advice after the app's access token could not be deleted before removing a server."),
                ])
            )
        case .signOut(.storage):
            (
                LocalizedStringResource("You are still signed in", comment: "Error title after signing out failed."),
                LocalizedStringResource("This device did not hand out or delete the login. Try again.", comment: "Error advice after signing out failed because of the device's keychain. 'Hand out' means: the protected storage of this device, the keychain, did not give it to the app. Nothing goes to other people.")
            )
        case .signOut(.noAnswer):
            (
                LocalizedStringResource("You are still signed in", comment: "Error title after signing out failed."),
                LocalizedStringResource("The server did not answer, so the token may be deleted or not. Try again, or sign out and keep the token.", comment: "Error advice when the answer to deleting an access token got lost.")
            )
        case .signOut(.tokenNotDeleted(.unauthorized)):
            (
                LocalizedStringResource("The token was not deleted", comment: "Error title. The server did not delete an access token. The reason follows."),
                LocalizedStringResource("The server does not accept this login any more, so it cannot delete the token with it. It may have expired. You can still sign out and keep the token.", comment: "Error advice when an access token cannot delete itself because the server refuses it.")
            )
        case .signOut(.tokenNotDeleted(.unreachable)):
            (
                LocalizedStringResource("The token was not deleted", comment: "Error title. The server did not delete an access token. The reason follows."),
                LocalizedStringResource("The server is not reachable. You are still signed in. Try again, or sign out and keep the token.", comment: "Error advice when the server cannot be reached to delete an access token.")
            )
        case .signOut(.tokenNotDeleted(.deadlinePassed)):
            (
                LocalizedStringResource("The token was not deleted", comment: "Error title. The server did not delete an access token. The reason follows."),
                LocalizedStringResource("Carnelian could not ask the server within 45 seconds, so nothing was sent. You are still signed in. Try again, or sign out and keep the token.", comment: "Error advice when deleting an access token took too long, for example because the app was in the background. Below the title 'The token was not deleted'.")
            )
        case .signOut(.tokenNotDeleted):
            (
                LocalizedStringResource("The token was not deleted", comment: "Error title. The server did not delete an access token. The reason follows."),
                LocalizedStringResource("The server did not delete it. You are still signed in. Try again, or sign out and keep the token.", comment: "Error advice when the server did not delete an access token.")
            )
        }
    }

    /// Why the app's own token may still be there.
    static func reason(_ problem: SignOutProblem) -> LocalizedStringResource {
        switch problem {
        case .storage:
            LocalizedStringResource("This device did not hand out the login or the confirmed certificate, or it did not delete the login.", comment: "Reason why a server was not removed. The device's keychain refused. 'Hand out' means: the protected storage of this device, the keychain, did not give it to the app. Nothing goes to other people.")
        case .noAnswer:
            LocalizedStringResource("The server did not answer, so the access token may be deleted or not.", comment: "Reason why a server was not removed. The answer to deleting an access token got lost.")
        case .tokenNotDeleted(.unauthorized):
            LocalizedStringResource("The server does not accept this login any more, so Carnelian cannot delete its access token with it. It may have expired.", comment: "Reason why a server was not removed. An access token cannot delete itself because the server refuses it.")
        case .tokenNotDeleted(.unreachable):
            LocalizedStringResource("The server is not reachable, so Carnelian could not delete its access token.", comment: "Reason why a server was not removed.")
        case .tokenNotDeleted(.deadlinePassed):
            LocalizedStringResource("Carnelian could not ask the server within 45 seconds to delete its access token, so nothing was sent.", comment: "Reason why a server was not removed from the list. It took too long, for example because the app was in the background. 'Its' is Carnelian: the access token that the app made for itself.")
        case .tokenNotDeleted:
            LocalizedStringResource("The server did not delete the access token that Carnelian made for itself.", comment: "Reason why a server was not removed.")
        }
    }

    private static let tryAgain = LocalizedStringResource("This device did not store it. Try again.", comment: "Error advice. 'It' can be a login, the new name of a server or the switch for read-only mode, the title above says which. If these have different genders, use a neutral form such as 'This was not stored on this device.'")
}
