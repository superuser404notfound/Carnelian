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
        case note(ConfirmedChanges.Note)

        var id: String {
            switch self {
            case .servers: "servers"
            case .settings(let server): "settings \(server?.id.uuidString ?? "")"
            case .note: "note"
            }
        }
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            // Out here, because the content changes while a sheet is open: a lock takes it away, and the first
            // server ends the screen the sheet came from.
            .sheet(item: $connecting.current, onDismiss: connecting.dismissed) { way in
                ConnectView(model: way) { server in
                    connecting.current = nil
                    panel = .settings(server)
                }
            }
            .sheet(item: $panel) { panel in
                switch panel {
                case .servers:
                    ServersView(servers: model.servers.servers, current: model.phase.server, choose: choose) { connect() }
                case .settings(let server):
                    AppSettingsView(model: model, tools: connectTools, server: server) { connect(to: $0) }
                case .note(let note):
                    ChangeNoteView(note: note)
                }
            }
            .onChange(of: waitingNote, initial: true) {
                guard let waitingNote else { return }
                panel = .note(waitingNote)
                model.changes.forgetNote()
            }
    }

    /// Waits for the unlock, and does not push away what the user has opened.
    private var waitingNote: ConfirmedChanges.Note? {
        model.phase.isLocked || panel != nil || connecting.current != nil ? nil : model.changes.note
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
                text: LocalizedStringResource("This device did not hand out your saved servers. Nothing was deleted. If trying again does not help, restart the device.", comment: "Error advice when the device's keychain does not hand out the list of servers. 'Hand out' means: the protected storage of this device, the keychain, did not give it to the app. Nothing goes to other people.")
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
                    text: LocalizedStringResource("This device did not hand out the login or the confirmed certificate for \(server.name.withBreakPoints). Nothing was deleted. Try again.", comment: "Error advice when the device's keychain refuses one login. The placeholder is the name of a server. 'Hand out' means: the protected storage of this device, the keychain, did not give it to the app. Nothing goes to other people.")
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
        case .certificateDamaged(let server):
            withSettings {
                MessageView(symbol: "lock.slash", title: DamagedCertificate.title, text: DamagedCertificate.advice) { waysOut(server) }
            }
        case .signedOut(let server):
            withSettings {
                let moved = model.servers.earlierAddress(of: server).map { MovedServerText(old: $0, new: server.address) }
                MessageView(
                    symbol: moved == nil ? "person.badge.key" : "exclamationmark.triangle.fill",
                    title: moved?.title ?? LocalizedStringResource("Not signed in", comment: "Title when this device has no login for the selected server."),
                    text: moved?.advice ?? LocalizedStringResource("This device has no login for \(server.name.withBreakPoints).", comment: "The placeholder is the name of a server.")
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
                    waysOut(server)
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

/// A synced server got another address on another device. Its login stays with the old one.
struct MovedServerText {
    let title = LocalizedStringResource("This server has a new address", comment: "Warning title. The address of a saved server was changed on another device of the user.")
    let advice: LocalizedStringResource

    init(old: ServerAddress, new: ServerAddress) {
        advice = LocalizedStringResource("It was changed on another of your devices, from \(old.origin.withBreakPoints) to \(new.origin.withBreakPoints). Sign in only if you know about this.", comment: "Warning before signing in to a server whose address changed. The placeholders are the old and the new address.")
    }
}

/// What came of a change whose page was gone before the user could see it.
struct ChangeNoteView: View {
    let note: ConfirmedChanges.Note
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Page {
                Heading(title)
                Text(plain: text)
            }
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar { DoneButton(action: dismiss.callAsFunction) }
        }
        .tint(Theme.accent)
        .presentationDetents([.medium, .large])
    }

    var title: LocalizedStringResource {
        if note.isUnsent { return LocalizedStringResource("Nothing was sent", comment: "Title of a note after unlocking the app. The app was about to save a policy and sent nothing to the server.") }
        return switch (note.change, note.isDone) {
        case (.peer, true): LocalizedStringResource("The change was saved", comment: "Title of a note after a change to a peer or a user worked.")
        case (.user, true): LocalizedStringResource("The change to the user worked", comment: "Title of a note after unlocking the app. A change to a user worked while the app was locked, for example a new role, blocking or approving.")
        case (.invitation, true): LocalizedStringResource("Invitation sent again", comment: "Title of a notice on the page of an invited user, also of a note after unlocking the app.")
        case (.group, true): LocalizedStringResource("The group was saved", comment: "Title of a note after unlocking the app. A new group or a change to one was saved while the app was locked. 'Group' is an ordinary word here, translate it.")
        case (.peer, false), (.user, false): LocalizedStringResource("A change was interrupted", comment: "Title of a note after unlocking the app. A change to a peer did not go through to its end, or it is not known whether a change to a user worked.")
        case (.invitation, false): LocalizedStringResource("Sending the invitation was interrupted", comment: "Title of a note after unlocking the app. It is not known whether an invitation was sent again.")
        case (.group, false), (.policy, false): LocalizedStringResource("Saving was interrupted", comment: "Title of a note after unlocking the app. It is not known whether a group or a policy was saved.")
        case (.peerDeletion, true): LocalizedStringResource("The peer was deleted", comment: "Title of a note after unlocking the app. Deleting a peer worked while the app was locked.")
        case (.userDeletion, true): LocalizedStringResource("The user was deleted", comment: "Title of a note after unlocking the app. Deleting a user worked while the app was locked. 'User' is an ordinary word here, translate it.")
        case (.groupDeletion, true): LocalizedStringResource("The group was deleted", comment: "Title of a note after unlocking the app. Deleting a group worked while the app was locked. 'Group' is an ordinary word here, translate it.")
        case (.inviteDeletion, true): LocalizedStringResource("The invite was deleted", comment: "Title of a note after unlocking the app. Deleting an invite worked while the app was locked.")
        case (.peerDeletion, false), (.userDeletion, false), (.groupDeletion, false), (.inviteDeletion, false), (.tokenDeletion, false), (.setupKeyDeletion, false), (.policyDeletion, false): LocalizedStringResource("Deleting was interrupted", comment: "Title of a note after unlocking the app. It is not known whether something, for example a peer or an access token, was deleted.")
        case (.newUser, true): LocalizedStringResource("The user was created", comment: "Title of a notice, also of a note after unlocking the app. 'User' is an ordinary word here, translate it.")
        case (.inviteRenewal, true): LocalizedStringResource("The new link was not shown", comment: "Title of a note after unlocking the app. An invite was renewed, and only the closed page could show its link.")
        case (.inviteRenewal, false): LocalizedStringResource("Renewing was interrupted", comment: "Title of a note after unlocking the app. It is not known whether an invite was renewed.")
        case (.secret, true): LocalizedStringResource("The new link or password was not shown", comment: "Title of a note after unlocking the app. It is an invite link or a password that only the closed page could show.")
        case (.newToken, true): LocalizedStringResource("The new token was not shown", comment: "Title of a note after unlocking the app. Only the closed page could show the access token.")
        case (.tokenDeletion, true): LocalizedStringResource("The token was deleted", comment: "Title of a note after unlocking the app. Deleting an access token worked while the app was locked.")
        case (.password, true): LocalizedStringResource("The password was changed", comment: "Title of a page after the own password was changed, also of a note after unlocking the app.")
        case (.password, false): LocalizedStringResource("Changing the password was interrupted", comment: "Title of a note after unlocking the app. It is not known whether the own password was changed.")
        case (.secret, false), (.newUser, false), (.newToken, false), (.newSetupKey, false), (.newPolicy, false): LocalizedStringResource("Creating was interrupted", comment: "Title of a note after unlocking the app. It is not known whether an access token, a setup key, an invite link, a user or a policy was made.")
        case (.setupKey, true): LocalizedStringResource("The setup key was changed", comment: "Title of a note after unlocking the app. The auto-assigned groups of a setup key were saved while the app was locked.")
        case (.setupKey, false): LocalizedStringResource("Changing the setup key was interrupted", comment: "Title of a note after unlocking the app. It is not known whether the auto-assigned groups of a setup key were saved.")
        case (.setupKeyRevocation, true): LocalizedStringResource("The setup key was revoked", comment: "Title of a note after unlocking the app. Revoking a setup key worked while the app was locked.")
        case (.setupKeyRevocation, false): LocalizedStringResource("Revoking was interrupted", comment: "Title of a note after unlocking the app. It is not known whether a setup key was revoked.")
        case (.setupKeyDeletion, true): LocalizedStringResource("The setup key was deleted", comment: "Title of a note after unlocking the app. Deleting a setup key worked while the app was locked.")
        case (.policySwitch, true): LocalizedStringResource("The policy was switched", comment: "Title of a note after unlocking the app. Switching a policy on or off worked while the app was locked. 'Policy' is a NetBird term.")
        case (.policySwitch, false): LocalizedStringResource("Switching was interrupted", comment: "Title of a note after unlocking the app. It is not known whether a policy was switched on or off.")
        case (.policyDeletion, true): LocalizedStringResource("The policy was deleted", comment: "Title of a note after unlocking the app. Deleting a policy worked while the app was locked. 'Policy' is a NetBird term.")
        case (.policy, true): LocalizedStringResource("The policy was saved", comment: "Title of a note after unlocking the app. A change to a policy worked while the app was locked. 'Policy' is a NetBird term.")
        case (.newPolicy, true): LocalizedStringResource("The policy was created", comment: "Title of a note after unlocking the app. A new policy was made while the app was locked. 'Policy' is a NetBird term.")
        case (.newSetupKey, true): LocalizedStringResource("The new setup key was not shown", comment: "Title of a note after unlocking the app. Only the closed page could show the key.")
        }
    }

    /// Read right after the unlock, when it is not known yet what the user may do. So it is worded for everybody.
    var text: LocalizedStringResource {
        if note.isUnsent {
            return LocalizedStringResource("The page was gone before Carnelian sent anything to the server. Open the form again if you still want to save the policy.", comment: "Note after unlocking the app, below 'Nothing was sent'. 'Policy' is a NetBird term.")
        }
        return switch (note.change, note.isDone) {
        case (.peer, true): LocalizedStringResource("Carnelian closed the page before you could see the result. Your change to a peer was saved completely.", comment: "Note after unlocking the app.")
        case (.peer, false): LocalizedStringResource("Carnelian closed the page before you could see the result. Some of your change to a peer may be saved and some not. Open that peer and check its values and groups.", comment: "Note after unlocking the app.")
        case (.peerDeletion, true): LocalizedStringResource("Carnelian closed the page before you could see the result. The peer is no longer on the server.", comment: "Note after unlocking the app.")
        case (.peerDeletion, false): LocalizedStringResource("Carnelian closed the page before you could see the result. The list shows whether the peer is still there.", comment: "Note after unlocking the app.")
        case (.user, true): LocalizedStringResource("Carnelian closed the page before you could see the result. Your change to a user worked.", comment: "Sentences in a note after unlocking the app, below 'The change to the user worked'. 'User' is an ordinary word here, translate it.")
        case (.invitation, true): LocalizedStringResource("Carnelian closed the page before you could see the result. The server says that it sent the invitation again.", comment: "Sentences in a note after unlocking the app, below 'Invitation sent again'. It is not known whether the message arrives.")
        case (.user, false): LocalizedStringResource("Carnelian closed the page before you could see the result. Your change to a user may have worked or not. Look for that user in the list and check the role, the groups and the status.", comment: "Sentences in a note after unlocking the app, below 'A change was interrupted'. 'User' is an ordinary word here, translate it.")
        case (.invitation, false): LocalizedStringResource("Carnelian closed the page before you could see the result. The invitation may have been sent again or not.", comment: "Sentences in a note after unlocking the app, below 'Sending the invitation was interrupted'.")
        case (.userDeletion, true): LocalizedStringResource("Carnelian closed the page before you could see the result. The user is no longer on the server.", comment: "Note after unlocking the app. 'User' is an ordinary word here, translate it.")
        case (.userDeletion, false): LocalizedStringResource("Carnelian closed the page before you could see the result. The list shows whether the user is still there.", comment: "Note after unlocking the app. 'User' is an ordinary word here, translate it.")
        case (.group, true): LocalizedStringResource("Carnelian closed the page before you could see the result. Your new or changed group is on the server.", comment: "Note after unlocking the app. 'Group' is an ordinary word here, translate it.")
        case (.group, false): LocalizedStringResource("Carnelian closed the page before you could see the result. Your new or changed group may be saved or not. Look for it in the list and check its name and its peers.", comment: "Note after unlocking the app. 'Group' is an ordinary word here, translate it.")
        case (.groupDeletion, true): LocalizedStringResource("Carnelian closed the page before you could see the result. The group is no longer on the server.", comment: "Note after unlocking the app. 'Group' is an ordinary word here, translate it.")
        case (.groupDeletion, false): LocalizedStringResource("Carnelian closed the page before you could see the result. The list shows whether the group is still there.", comment: "Note after unlocking the app. 'Group' is an ordinary word here, translate it.")
        case (.inviteDeletion, true): LocalizedStringResource("Carnelian closed the page before you could see the result. The invite is no longer on the server.", comment: "Note after unlocking the app.")
        case (.inviteDeletion, false): LocalizedStringResource("Carnelian closed the page before you could see the result. The list of invites shows whether it is still there.", comment: "Note after unlocking the app.")
        case (.newUser, true): LocalizedStringResource("Carnelian closed the page before you could see the result. The new user is on the server.", comment: "Note after unlocking the app. 'User' is an ordinary word here, translate it.")
        case (.newUser, false): LocalizedStringResource("Carnelian closed the page before you could see the result. The new user may be on the server or not. Look for this user in the list before you try again.", comment: "Note after unlocking the app. 'User' is an ordinary word here, translate it.")
        case (.inviteRenewal, true): LocalizedStringResource("Carnelian closed the page before you could see the new link of an invite, and it cannot be shown any more. The old link does not work any more either. Somebody who may change users can renew the invite again to get a link.", comment: "Note after unlocking the app.")
        case (.inviteRenewal, false): LocalizedStringResource("Carnelian closed the page before you could see the result. The invite may be renewed or not, so its old link may not work any more. Somebody who may change users can renew it again to get a link that works.", comment: "Note after unlocking the app.")
        case (.secret, true): LocalizedStringResource("Carnelian closed the page before you could see a new invite link or password. It cannot be shown any more. The invite or the user has to be deleted and made again, by somebody who may do that. An invite can also be renewed.", comment: "Note after unlocking the app. One text for both.")
        case (.secret, false): LocalizedStringResource("Carnelian closed the page before you could see the result. A new invite link or password may have been made, but it cannot be shown any more. If the list has the invite or the user, it has to be deleted and made again, by somebody who may do that. An invite can also be renewed.", comment: "Note after unlocking the app. One text for both.")
        case (.newToken, true): LocalizedStringResource("Carnelian closed the page before you could see a new access token, and it cannot be shown any more. It is in the list on the page of its user. It should be deleted there, by somebody who may do that.", comment: "Note after unlocking the app.")
        case (.newToken, false): LocalizedStringResource("Carnelian closed the page before you could see the result. There may be a new access token that nobody has seen. If the list on the page of its user has it, it should be deleted there, by somebody who may do that.", comment: "Note after unlocking the app.")
        case (.tokenDeletion, true): LocalizedStringResource("Carnelian closed the page before you could see the result. The access token is no longer on the server.", comment: "Note after unlocking the app.")
        case (.tokenDeletion, false): LocalizedStringResource("Carnelian closed the page before you could see the result. The list on the page of its user shows whether the access token is still there.", comment: "Note after unlocking the app.")
        case (.password, true): LocalizedStringResource("Carnelian closed the page before you could see the result. Your new password works now. Access tokens and logins from before go on working.", comment: "Note after unlocking the app.")
        case (.password, false): LocalizedStringResource("Carnelian closed the page before you could see the result. Your password may have been changed or not. The next time you sign in, try the new one first and then the old one.", comment: "Note after unlocking the app.")
        case (.setupKey, true): LocalizedStringResource("Carnelian closed the page before you could see the result. The auto-assigned groups of your setup key were saved.", comment: "Note after unlocking the app.")
        case (.setupKey, false): LocalizedStringResource("Carnelian closed the page before you could see the result. The auto-assigned groups of your setup key may be saved or not. Look for the key in the list and check its groups.", comment: "Note after unlocking the app.")
        case (.setupKeyRevocation, true): LocalizedStringResource("Carnelian closed the page before you could see the result. The setup key is revoked, and nobody can add a device with it any more.", comment: "Note after unlocking the app.")
        case (.setupKeyRevocation, false): LocalizedStringResource("Carnelian closed the page before you could see the result. The setup key may still work. Look for it in the list and check whether it is revoked.", comment: "Note after unlocking the app.")
        case (.setupKeyDeletion, true): LocalizedStringResource("Carnelian closed the page before you could see the result. The setup key is no longer on the server.", comment: "Note after unlocking the app.")
        case (.setupKeyDeletion, false): LocalizedStringResource("Carnelian closed the page before you could see the result. The list shows whether the setup key is still there.", comment: "Note after unlocking the app.")
        case (.policySwitch, true): LocalizedStringResource("The page was gone before you could see the result. Your policy is on or off now, as you wanted.", comment: "Note after unlocking the app, or after leaving the page too early. 'Policy' is a NetBird term.")
        case (.policySwitch, false): LocalizedStringResource("The page was gone before you could see the result. Your policy may be switched or not. Look for it in the list and check whether it is on.", comment: "Note after unlocking the app, or after leaving the page too early. 'Policy' is a NetBird term.")
        case (.policyDeletion, true): LocalizedStringResource("The page was gone before you could see the result. The policy is no longer on the server.", comment: "Note after unlocking the app, or after leaving the page too early. 'Policy' is a NetBird term.")
        case (.policyDeletion, false): LocalizedStringResource("The page was gone before you could see the result. The list shows whether the policy is still there.", comment: "Note after unlocking the app, or after leaving the page too early. 'Policy' is a NetBird term.")
        case (.policy, true): LocalizedStringResource("The page was gone before you could see the result. Your change to a policy is on the server.", comment: "Note after unlocking the app, or after leaving the page too early. 'Policy' is a NetBird term.")
        case (.policy, false): LocalizedStringResource("The page was gone before you could see the result. Your change to a policy may be saved or not. Look for the policy in the list and check what it allows.", comment: "Note after unlocking the app, or after leaving the page too early. 'Policy' is a NetBird term.")
        case (.newPolicy, true): LocalizedStringResource("The page was gone before you could see the result. The new policy is on the server.", comment: "Note after unlocking the app, or after leaving the page too early. 'Policy' is a NetBird term.")
        case (.newPolicy, false): LocalizedStringResource("The page was gone before you could see the result. The new policy may be on the server or not. Look for it in the list before you try again.", comment: "Note after unlocking the app, or after leaving the page too early. 'Policy' is a NetBird term.")
        case (.newSetupKey, true): LocalizedStringResource("Carnelian closed the page before you could see a new setup key, and it cannot be shown any more. It should be deleted in the list of setup keys, by somebody who may do that.", comment: "Note after unlocking the app.")
        case (.newSetupKey, false): LocalizedStringResource("Carnelian closed the page before you could see the result. There may be a new setup key that nobody has seen. If the list of setup keys has it, it should be deleted there, by somebody who may do that.", comment: "Note after unlocking the app.")
        }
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
