import NetBirdKit
import SwiftUI

/// The form for a new user, and in its place what came of it.
struct NewUserView: View {
    @Bindable var model: NewUserModel
    let session: ServerSession
    let openInvites: () -> Void
    /// Closes everything. With a user, their page opens.
    let finish: (User?) -> Void
    @State private var warning: ChangeWarning?

    static func title(isServiceUser: Bool) -> LocalizedStringResource {
        isServiceUser
            ? LocalizedStringResource("New service user", comment: "Title of the form for a new service user, and the button that opens it. Service users are for programs. 'Service user' is a NetBird term.")
            : LocalizedStringResource("New user", comment: "Title of the form for a new user, and the button that opens it. 'User' is an ordinary word here, translate it.")
    }

    static func nameTitle(isServiceUser: Bool) -> LocalizedStringResource {
        isServiceUser
            ? LocalizedStringResource("Name", comment: "Label of the field with the name of a server, a peer, a group, a policy, a setup key, a service user or an access token. The name of a person has a text of its own.")
            : LocalizedStringResource("Name of a person", defaultValue: "Name", comment: "Label of the field with the name of a person, in the form for a new user. Use the word for a person’s name, if your language has another one for things.")
    }
    private static let emailTitle = LocalizedStringResource("Email address", comment: "Label of the field for the email address of a new user.")

    var body: some View {
        switch model.ending {
        case .secret(let secret, let id)?:
            SecretPage(secret: secret, wayBack: secret.kind.wayBack(in: session)) { finish(id.flatMap(model.user)) }
        case .created(let user)?:
            // Only for a moment.
            ProgressView().onAppear { finish(user) }
        case .inviteWithoutLink?: outcome(action: LocalizedStringResource("Show the invites", comment: "Button that opens the list of invites."), perform: openInvites)
        case .userWithoutPassword(let user)?, .found(let user, _)?: outcome(action: Self.openUser) { finish(user) }
        case nil: form
        }
    }

    private func outcome(action: LocalizedStringResource, perform: @escaping () -> Void) -> some View {
        model.outcome(in: session).map { Outcome(title: $0.title, text: $0.text, action: action, perform: perform, close: { finish(nil) }) }
    }

    private static let openUser = LocalizedStringResource("Open the user", comment: "Button that opens the page of a user. 'User' is an ordinary word here, translate it.")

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
            Sentences(texts: model.noticeSentences)
            if let quote = model.quote { Text(verbatim: quote) }
        }
    }

    @ViewBuilder private var fields: some View {
        let nameTitle = Self.nameTitle(isServiceUser: model.isServiceUser)
        Field(nameTitle) {
            TextField(text: $model.name) { Text(plain: nameTitle) }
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
        SettingsSection(title: LocalizedStringResource("How this person gets access", comment: "Heading in the form for a new user, above the choice between an invite link and a password.")) {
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
        case .link: LocalizedStringResource("You send a link to this person, who then chooses a password.", comment: "Below the choice 'Invite link' in the form for a new user.")
        case .password: LocalizedStringResource("The server makes up a password, and you give it to this person.", comment: "Below the choice 'With a password' in the form for a new user.")
        case .invitation: LocalizedStringResource("The server asks the login service of this network to invite this person. That service decides whether a message goes out.", comment: "Below the choice 'Send an invitation' in the form for a new user.")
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

/// What came of a form, if there is no secret to show.
struct Outcome: View {
    let title, text: LocalizedStringResource
    var action: LocalizedStringResource?
    var perform: () -> Void = {}
    let close: () -> Void

    var body: some View {
        NavigationStack {
            Page {
                Heading(title)
                Text(plain: text)
                if let action { WorkButton(action) { perform() } }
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
            if let hint = input.hint { FieldHint(hint) }
            Text("Invite links lead there. Change it if your dashboard has another address than the server. Whoever runs that address can use the links.", comment: "Below the field for the address of the NetBird dashboard.")
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
        }
    }
}
