import NetBirdKit
import SwiftUI

/// The form for a peer.
struct PeerEditView: View {
    @Bindable var model: PeerEditModel
    let rights: PeerRights
    /// The form has nothing left to do.
    let finish: () -> Void
    @State private var warning: ChangeWarning?
    @Environment(\.dismiss) private var dismiss

    static let sshTitle = LocalizedStringResource("SSH access", comment: "Setting of a peer: SSH through NetBird.")
    static let loginTitle = LocalizedStringResource("Login expires", comment: "Setting of a peer: its user has to sign in again after some time.")
    static let inactivityTitle = LocalizedStringResource("Login expires when inactive", comment: "Setting of a peer: its user has to sign in again after the peer was offline for some time.")

    var body: some View {
        NavigationStack {
            Page(spacing: 24) {
                if let problem = model.problem { problemNotice(problem) }
                if model.conflicts.isEmpty {
                    if rights.changesPeers { fields }
                    if rights.changesGroups { groups }
                } else {
                    PeerConflictView(model: model)
                }
            }
            .disabled(model.isSaving)
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .navigationTitle(Text("Edit peer", comment: "Title of the form for a peer. 'Peer' is a NetBird term."))
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: dismiss.callAsFunction) {
                        Text("Cancel", comment: "Button that closes a confirmation without changing anything.")
                    }
                    .disabled(model.isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.isSaving {
                        ProgressView()
                    } else {
                        Button(action: save) {
                            Text("Save", comment: "Button that saves the form for a peer.")
                        }
                        .disabled(!model.canSave)
                    }
                }
            }
        }
        .tint(Theme.accent)
        .interactiveDismissDisabled(model.isSaving || model.hasChanges)
        .confirmChange(item: $warning)
        // The question goes first, it would be left without its page.
        .onChange(of: model.report != nil && warning == nil) { if model.report != nil, warning == nil { finish() } }
        .onChange(of: model.problem) {
            guard let problem = model.problem else { return }
            AccessibilityNotification.Announcement([Self.title(problem), Self.text(problem).advice].map { String(localized: $0) }.joined(separator: " ")).post()
        }
    }

    private func save() {
        model.resolve()
        // A value from the server can be one that the form does not take.
        guard model.invalid.isEmpty else { return }
        if let question = model.warning() {
            warning = question
        } else {
            // Not tied to the view: a lock takes it away, and a change goes on to its end.
            Task { await model.save() }
        }
    }

    // MARK: Problems

    private static func text(_ problem: PeerEditModel.Problem) -> ErrorText {
        switch problem {
        case .error(let error): ErrorText(error)
        case .nothingSaved: ErrorText(.unexpectedResponse)
        case .onlyAddressSaved(_, let error), .addressUnknown(let error): ErrorText(error)
        }
    }

    private static func title(_ problem: PeerEditModel.Problem) -> LocalizedStringResource {
        switch problem {
        case .error, .nothingSaved: LocalizedStringResource("Nothing was saved", comment: "Error title above a form. The reason follows.")
        case .onlyAddressSaved(let addresses, _): LocalizedStringResource("Only this was saved: \(addresses.map(\.withBreakPoints).joined(separator: ", "))", comment: "Error title above the form for a peer. The placeholder is one or two IP addresses. Why the rest was not saved follows.")
        case .addressUnknown: LocalizedStringResource("Not everything was saved. The new address may have been.", comment: "Error title above the form for a peer. The reason follows.")
        }
    }

    private func problemNotice(_ problem: PeerEditModel.Problem) -> some View {
        let text = Self.text(problem)
        return Notice {
            Text(plain: Self.title(problem))
                .font(.headline)
            Text(plain: text.advice)
            if let quote = text.quote { Text(verbatim: quote) }
        }
    }

    // MARK: Fields

    @ViewBuilder private var fields: some View {
        if model.fields.contains(.name) {
            field(.name, LocalizedStringResource("Name", comment: "Label of the field with the name of a server or a peer."), $model.name,
                  LocalizedStringResource("A peer needs a name.", comment: "Below the empty name field of a peer."))
        }
        if model.fields.contains(.ip) {
            field(.ip, LocalizedStringResource("Address", comment: "Label of a peer's address in the NetBird network."), $model.ip,
                  LocalizedStringResource("This is not an IPv4 address.", comment: "Below a field for an IP address."))
                .keyboardType(.numbersAndPunctuation)
        }
        if model.fields.contains(.ipv6) {
            field(.ipv6, LocalizedStringResource("IPv6 address", comment: "Label of a peer's address in the NetBird network."), $model.ipv6,
                  LocalizedStringResource("This is not an IPv6 address.", comment: "Below a field for an IP address."))
                .keyboardType(.asciiCapable)
        }
        let switches = switches
        if !switches.isEmpty {
            SettingsSection(title: LocalizedStringResource("Settings", comment: "Heading above the settings of a peer.")) {
                Card {
                    ForEach(switches, id: \.title.key) { item in
                        if item.title.key != switches.first?.title.key { RowSeparator() }
                        Toggle(isOn: item.isOn) { Text(plain: item.title) }
                            .padding(14)
                    }
                }
            }
        }
    }

    private var switches: [(title: LocalizedStringResource, isOn: Binding<Bool>)] {
        var switches: [(title: LocalizedStringResource, isOn: Binding<Bool>)] = []
        if model.fields.contains(.ssh) { switches.append((Self.sshTitle, $model.isSSHEnabled)) }
        // The server refuses to turn these on for a peer that joined with a setup key and has no user.
        let hasUser = model.original.userID?.isEmpty == false
        if model.fields.contains(.loginExpiration), hasUser || model.original.isLoginExpirationEnabled == true {
            switches.append((Self.loginTitle, $model.isLoginExpirationEnabled))
        }
        if model.fields.contains(.inactivityExpiration), hasUser || model.original.isInactivityExpirationEnabled == true {
            switches.append((Self.inactivityTitle, $model.isInactivityExpirationEnabled))
        }
        return switches
    }

    private func field(_ field: PeerEditModel.Field, _ label: LocalizedStringResource, _ text: Binding<String>, _ hint: LocalizedStringResource) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Field(label) {
                // An address has to be readable to its end, an IPv6 one does not fit on a line.
                TextField(text: field == .name ? text : text.withoutLineBreaks, axis: field == .name ? .horizontal : .vertical) { Text(plain: label) }
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
            }
            if model.invalid.contains(field) {
                Text(plain: hint)
                    .font(.subheadline)
                    .foregroundStyle(Theme.accent)
            }
        }
    }

    // MARK: Groups

    @ViewBuilder private var groups: some View {
        if model.groupsBefore == nil {
            Notice {
                Text("Carnelian could not read all groups completely, so it does not change the groups of this peer. Close this page and try again, or use the NetBird dashboard.", comment: "In place of the groups in the form for a peer.")
                if let problem = model.groupsProblem {
                    let text = ErrorText(problem)
                    Text(plain: text.advice)
                    if let quote = text.quote { Text(verbatim: quote) }
                }
            }
        } else {
            SettingsSection(
                title: Area.groups.title,
                note: LocalizedStringResource("Every peer is in the group All.", comment: "Note below the groups in the form for a peer. 'All' is the name of a NetBird group, do not translate it.")
            ) {
                Card {
                    LazyVStack(spacing: 0) {
                        ForEach(model.groups) { group in
                            if group.id != model.groups.first?.id { RowSeparator() }
                            let isMember = model.groupIDs.contains(group.id)
                            ChoiceRow(isChosen: isMember) { model.setMembership(in: group, !isMember) } content: { Text(name: group.displayName) }
                                .disabled(group.isAll)
                        }
                    }
                }
            }
        }
    }
}

/// Both values of every field that somebody else changed meanwhile.
private struct PeerConflictView: View {
    @Bindable var model: PeerEditModel

    var body: some View {
        Notice {
            Text("Someone else changed this peer", comment: "Title of a notice. Two people edited the same peer.")
                .font(.headline)
            Text("Nothing was saved yet. Choose which value to keep, then save again.", comment: "Text of a notice. Two people edited the same peer.")
        }
        ForEach(model.conflicts, id: \.field) { conflict in
            SettingsSection(title: Self.title(conflict.field)) {
                Card {
                    choice(conflict, .mine, LocalizedStringResource("Your value", comment: "Above one of two values to choose from."), conflict.mine)
                    RowSeparator()
                    choice(conflict, .theirs, LocalizedStringResource("Now on the server", comment: "Above one of two values to choose from."), conflict.theirs)
                }
            }
        }
    }

    private func choice(_ conflict: FieldConflict, _ side: PeerEditModel.Side, _ label: LocalizedStringResource, _ value: JSONValue?) -> some View {
        ChoiceRow(isChosen: model.choices[conflict.field] == side) { model.choices[conflict.field] = side } content: {
            Text(plain: label)
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
            switch value {
            case .string(let text)? where !text.isEmpty: Text(name: text)
            case .bool(let isOn)?: Text(plain: isOn.title)
            default: Text("Empty", comment: "In place of a value that is not there.")
            }
        }
    }

    private static func title(_ field: String) -> LocalizedStringResource {
        switch PeerEditModel.Field(rawValue: field) {
        case .name?, nil: LocalizedStringResource("Name", comment: "Label of the field with the name of a server or a peer.")
        case .ip?: LocalizedStringResource("Address", comment: "Label of a peer's address in the NetBird network.")
        case .ipv6?: LocalizedStringResource("IPv6 address", comment: "Label of a peer's address in the NetBird network.")
        case .ssh?: PeerEditView.sshTitle
        case .loginExpiration?: PeerEditView.loginTitle
        case .inactivityExpiration?: PeerEditView.inactivityTitle
        }
    }
}

private extension Binding<String> {
    /// A field with several lines takes a line break from the return key and from what is pasted.
    var withoutLineBreaks: Binding<String> {
        Binding { wrappedValue } set: { wrappedValue = $0.filter { !$0.isNewline } }
    }
}
