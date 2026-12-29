import NetBirdKit
import SwiftUI

/// The form for a new user, and in its place what came of it.
struct NewUserView: View {
    @Bindable var model: NewUserModel
    let openInvites: () -> Void
    /// Closes everything. With a user, their page opens.
    let finish: (User?) -> Void
    @State private var warning: ChangeWarning?

    static func title(isServiceUser: Bool) -> LocalizedStringResource {
        isServiceUser
            ? LocalizedStringResource("New service user", comment: "Title of the form for a new service user, and the button that opens it. Service users are for programs. 'Service user' is a NetBird term.")
            : LocalizedStringResource("New user", comment: "Title of the form for a new user, and the button that opens it. 'User' is a NetBird term.")
    }

    private static let nameTitle = LocalizedStringResource("Name", comment: "Label of the field with the name of a server, a peer or a group.")
    private static let emailTitle = LocalizedStringResource("Email address", comment: "Label of the field for the email address of a new user.")

    var body: some View {
        switch model.ending {
        case .secret(let secret, let id)?:
            SecretPage(secret: secret) { finish(id.flatMap(model.user)) }
        case .created(let user)?:
            // Only for a moment.
            ProgressView().onAppear { finish(user) }
        case .inviteWithoutLink(let email)?:
            Outcome(
                title: LocalizedStringResource("The link did not arrive", comment: "Title of a page. An invite was made, but its link is lost."),
                text: LocalizedStringResource("There is an invite for \(email.withBreakPoints) on the server now, but Carnelian did not get its link and cannot fetch it later. Renew the invite to get a new link, or delete it.", comment: "On the page after a new invite whose link is lost. The placeholder is an email address."),
                action: LocalizedStringResource("Show the invites", comment: "Button that opens the list of invites."), perform: openInvites, close: { finish(nil) }
            )
        case .userWithoutPassword(let user)?:
            Outcome(
                title: LocalizedStringResource("The password did not arrive", comment: "Title of a page. A user was made, but their password is lost."),
                text: LocalizedStringResource("\(user.displayName.withBreakPoints) is on the server now, but Carnelian did not get the password and cannot fetch it later. Delete the user and create them again.", comment: "On the page after a new user whose password is lost. The placeholder is the name of the user."),
                action: Self.openUser, perform: { finish(user) }, close: { finish(nil) }
            )
        case .found(let user)?:
            Outcome(
                title: NewUserModel.maybeCreated,
                text: model.hasBuiltInLogin == nil && model.way == .password
                    ? LocalizedStringResource("The server did not confirm the new user, but \(user.displayName.withBreakPoints) is in the list now. If the server made up a password, it is lost. Then delete the user and create them again.", comment: "On the page after a new user that the server did not confirm. The placeholder is the name of the user.")
                    : LocalizedStringResource("The server did not confirm the new user, but \(user.displayName.withBreakPoints) is in the list now.", comment: "On the page after a new user that the server did not confirm. The placeholder is the name of the user."),
                action: Self.openUser, perform: { finish(user) }, close: { finish(nil) }
            )
        case nil: form
        }
    }

    private static let openUser = LocalizedStringResource("Open the user", comment: "Button that opens the page of a user. 'User' is a NetBird term.")

    private var form: some View {
        FormShell(
            title: Self.title(isServiceUser: model.isServiceUser), canSave: model.canSave, isSaving: model.isSaving, hasChanges: model.hasChanges,
            isDone: false, attemptCount: model.attemptCount, noticeCount: model.attemptCount, questionCount: 0, result: result, question: { nil },
            warning: $warning,
            // Not tied to the view: a lock takes it away, and a change goes on to its end.
            save: { Task { await model.save() } }, finish: {}
        ) {
            if model.isSwitchedOff {
                Notice {
                    Text("Local logins are switched off in this network, so nobody can be invited or created here. New users come in through the login service.", comment: "In place of the form for a new user. The built-in login of NetBird does not take local users.")
                }
            } else {
                if model.hasNotice { notice }
                fields
                if !model.isServiceUser { ways }
                role
                if !model.isServiceUser { groups }
            }
        }
    }

    private func result() -> [LocalizedStringResource] { [model.noticeTitle] + model.noticeSentences }

    private var notice: some View {
        Notice {
            Text(plain: model.noticeTitle)
                .font(.headline)
            ForEach(model.noticeSentences.indices, id: \.self) { Text(plain: model.noticeSentences[$0]) }
            if let quote = model.quote { Text(verbatim: quote) }
        }
    }

    @ViewBuilder private var fields: some View {
        Field(Self.nameTitle) {
            TextField(text: $model.name) { Text(plain: Self.nameTitle) }
                .autocorrectionDisabled()
                .textInputAutocapitalization(model.isServiceUser ? .never : .words)
                .submitLabel(.done)
        }
        if !model.isServiceUser {
            VStack(alignment: .leading, spacing: 6) {
                // An address has to be readable to its end.
                Field(Self.emailTitle) {
                    TextField(text: $model.email.withoutLineBreaks, axis: .vertical) { Text(plain: Self.emailTitle) }
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        .submitLabel(.done)
                }
                // Not already when an empty form opens.
                if !model.email.isEmpty, model.isEmailWrong {
                    FieldHint(LocalizedStringResource("This is not an email address.", comment: "Below the field for the email address of a new user."))
                }
            }
        }
    }

    // MARK: The way in

    @ViewBuilder private var ways: some View {
        SettingsSection(title: LocalizedStringResource("How they get in", comment: "Heading in the form for a new user, above the choice between an invite link and a password.")) {
            Card {
                ForEach(model.ways, id: \.self) { way in
                    if way != model.ways.first { RowSeparator() }
                    ChoiceRow(isChosen: model.way == way) { model.way = way } content: {
                        Text(plain: title(way))
                        Text(plain: explanation(way))
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondaryInk)
                    }
                }
            }
        }
        if model.way == .link {
            Card {
                DaysRow(
                    title: LocalizedStringResource("The link works for \(model.days) days", comment: "In the form for a new user, beside the buttons to change the number."),
                    days: $model.days, range: UserRepository.inviteDays
                )
            }
            DashboardField(input: model.dashboard)
        }
    }

    private func title(_ way: NewUserModel.Way) -> LocalizedStringResource {
        switch way {
        case .link: ShownSecret.Kind.inviteLink(email: "", expiresAt: nil).title
        case .password: LocalizedStringResource("With a password", comment: "Choice in the form for a new user. The server makes up the password.")
        case .invitation: LocalizedStringResource("Send an invitation", comment: "Choice in the form for a new user, if the network has another login service than the one of NetBird.")
        }
    }

    private func explanation(_ way: NewUserModel.Way) -> LocalizedStringResource {
        switch way {
        case .link: LocalizedStringResource("You send them a link, and they choose a password.", comment: "Below the choice 'Invite link' in the form for a new user.")
        case .password: LocalizedStringResource("The server makes up a password, and you give it to them.", comment: "Below the choice 'With a password' in the form for a new user.")
        case .invitation: LocalizedStringResource("The server asks the login service of this network to invite them. That service decides whether a message goes out.", comment: "Below the choice 'Send an invitation' in the form for a new user.")
        }
    }

    // MARK: Role and groups

    private var role: some View {
        SettingsSection(title: UserView.roleTitle) {
            Card {
                ForEach(model.roles, id: \.self) { role in
                    if role != model.roles.first { RowSeparator() }
                    ChoiceRow(isChosen: model.role == role) { model.role = role } content: { Text(plain: UserRole.title(role)) }
                }
            }
        }
    }

    @ViewBuilder private var groups: some View {
        if let groups = model.groups {
            if !groups.isEmpty {
                SettingsSection(
                    title: UserView.groupsTitle,
                    note: LocalizedStringResource("New peers of this user join these groups by themselves.", comment: "Note below the auto-assigned groups in the form for a user.")
                ) { GroupPicker(groups: groups, chosen: $model.autoGroupIDs) }
            }
        } else {
            Notice {
                Text("Carnelian could not read the groups, so you cannot choose any here. You can do that later on the page of the user.", comment: "In place of the groups in the form for a new user.")
            }
        }
    }
}

/// Not the stepper of the system: it is lower than 44 points and does not grow with the text.
private struct DaysRow: View {
    let title: LocalizedStringResource
    @Binding var days: Int
    let range: ClosedRange<Int>

    var body: some View {
        HStack(spacing: 4) {
            Text(plain: title)
                .frame(maxWidth: .infinity, alignment: .leading)
            button("minus.circle", by: -1)
            button("plus.circle", by: 1)
        }
        .padding(.leading, 14)
        .padding([.vertical, .trailing], 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(plain: title))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: change(by: 1)
            case .decrement: change(by: -1)
            @unknown default: break
            }
        }
    }

    private func change(by step: Int) { if range.contains(days + step) { days += step } }

    private func button(_ symbol: String, by step: Int) -> some View {
        Button { change(by: step) } label: {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(range.contains(days + step) ? Theme.accent : Theme.secondaryInk)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // Goes on while the finger stays, 30 days are a long way.
        .buttonRepeatBehavior(.enabled)
        .disabled(!range.contains(days + step))
    }
}

/// What came of a new user, if there is no secret to show.
private struct Outcome: View {
    let title, text, action: LocalizedStringResource
    let perform, close: () -> Void

    var body: some View {
        NavigationStack {
            Page {
                Heading(title)
                Text(plain: text)
                WorkButton(action) { perform() }
            }
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar { DoneButton(action: close) }
        }
        .tint(Theme.accent)
        .onAppear { announce([title, text]) }
    }
}

struct FieldHint: View {
    let text: LocalizedStringResource

    init(_ text: LocalizedStringResource) { self.text = text }

    var body: some View {
        Text(plain: text)
            .font(.subheadline)
            .foregroundStyle(Theme.accent)
    }
}

/// Where the links lead to. The server does not tell.
struct DashboardField: View {
    @Bindable var input: DashboardInput

    private static let title = LocalizedStringResource("Address of the dashboard", comment: "Label of the field for the address of the NetBird web dashboard. Invite links lead there.")
    static let notStored = LocalizedStringResource("This device could not keep the address of the dashboard, so Carnelian sent nothing. Try again.", comment: "Notice in the form for a new user and above the list of invites.")

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Field(Self.title) {
                TextField(text: $input.text.withoutLineBreaks, axis: .vertical) { Text(plain: Self.title) }
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .submitLabel(.done)
            }
            switch input.problem {
            case .empty?: FieldHint(LocalizedStringResource("Enter the address of the NetBird dashboard.", comment: "Below the empty field for the address of the dashboard."))
            case .notHTTPS?: FieldHint(LocalizedStringResource("Only an address with https is possible. The link has a secret in it.", comment: "Below the field for the address of the dashboard, if it starts with http://."))
            case .invalid?: FieldHint(LocalizedStringResource("This is not an address.", comment: "Below the field for the address of the dashboard."))
            case nil: EmptyView()
            }
            Text("Invite links lead there. Change it if your dashboard has another address than the server. Whoever runs that address can use the links.", comment: "Below the field for the address of the NetBird dashboard.")
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
        }
    }
}
