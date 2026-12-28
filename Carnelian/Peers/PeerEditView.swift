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

    var body: some View {
        NavigationStack {
            Page(spacing: 24) {
                if model.conflicts.isEmpty, model.problem != nil || model.saved != .nothing { problemNotice }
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
        // Not `problem`: two attempts can fail the same way, and a conflict has none.
        .onChange(of: model.isSaving) {
            guard !model.isSaving, model.report == nil else { return }
            var sentences = [model.saved.title]
            if !model.conflicts.isEmpty { sentences = [PeerConflictView.title, model.saved.title, PeerConflictView.advice] }
            if let problem = model.problem { sentences.append(ErrorText(problem).advice) }
            AccessibilityNotification.Announcement(sentences.map { String(localized: $0) }.joined(separator: " ")).post()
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

    private var problemNotice: some View {
        Notice {
            Text(plain: model.saved.title)
                .font(.headline)
            if let text = model.problem.map(ErrorText.init) {
                Text(plain: text.advice)
                if let quote = text.quote { Text(verbatim: quote) }
            }
        }
    }

    // MARK: Fields

    @ViewBuilder private var fields: some View {
        if model.fields.contains(.name) {
            field(.name, $model.name,
                  LocalizedStringResource("A peer needs a name.", comment: "Below the empty name field of a peer."))
        }
        if model.fields.contains(.ip) {
            field(.ip, $model.ip,
                  LocalizedStringResource("This is not an IPv4 address.", comment: "Below a field for an IP address."))
                .keyboardType(.numbersAndPunctuation)
        }
        if model.fields.contains(.ipv6) {
            field(.ipv6, $model.ipv6,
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
        if model.fields.contains(.ssh) { switches.append((PeerEditModel.Field.ssh.title, $model.isSSHEnabled)) }
        // The server refuses to turn these on for a peer that joined with a setup key and has no user.
        let hasUser = model.original.userID?.isEmpty == false
        if model.fields.contains(.loginExpiration), hasUser || model.original.isLoginExpirationEnabled == true {
            switches.append((PeerEditModel.Field.loginExpiration.title, $model.isLoginExpirationEnabled))
        }
        if model.fields.contains(.inactivityExpiration), hasUser || model.original.isInactivityExpirationEnabled == true {
            switches.append((PeerEditModel.Field.inactivityExpiration.title, $model.isInactivityExpirationEnabled))
        }
        return switches
    }

    private func field(_ field: PeerEditModel.Field, _ text: Binding<String>, _ hint: LocalizedStringResource) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Field(field.title) {
                // An address has to be readable to its end, an IPv6 one does not fit on a line.
                TextField(text: field == .name ? text : text.withoutLineBreaks, axis: field == .name ? .horizontal : .vertical) { Text(plain: field.title) }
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

    static let title = LocalizedStringResource("Someone else changed this peer", comment: "Title of a notice. Two people edited the same peer.")
    static let advice = LocalizedStringResource("Choose which value to keep, then save again.", comment: "Text of a notice. Two people edited the same peer.")

    var body: some View {
        Notice {
            Text(plain: Self.title)
                .font(.headline)
            Text(plain: model.saved.title)
            Text(plain: Self.advice)
        }
        ForEach(model.conflicts, id: \.field) { conflict in
            SettingsSection(title: (PeerEditModel.Field(rawValue: conflict.field) ?? .name).title) {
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
}

extension PeerEditModel.Field {
    var title: LocalizedStringResource {
        switch self {
        case .name: LocalizedStringResource("Name", comment: "Label of the field with the name of a server or a peer.")
        case .ip: LocalizedStringResource("Address", comment: "Label of a peer's address in the NetBird network.")
        case .ipv6: LocalizedStringResource("IPv6 address", comment: "Label of a peer's address in the NetBird network.")
        case .ssh: LocalizedStringResource("SSH access", comment: "Setting of a peer: SSH through NetBird.")
        case .loginExpiration: LocalizedStringResource("Login expires", comment: "Setting of a peer: its user has to sign in again after some time.")
        case .inactivityExpiration: LocalizedStringResource("Login expires when inactive", comment: "Setting of a peer: its user has to sign in again after the peer was offline for some time.")
        }
    }
}

private extension Binding<String> {
    /// A field with several lines takes a line break from the return key and from what is pasted.
    var withoutLineBreaks: Binding<String> {
        Binding { wrappedValue } set: { wrappedValue = $0.filter { !$0.isNewline } }
    }
}
