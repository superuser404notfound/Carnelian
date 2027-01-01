import NetBirdKit
import SwiftUI

struct SetupKeyView: View {
    let keys: SetupKeyStore
    /// Not kept in the model: read-only mode can change while the page is open.
    let session: ServerSession
    /// The list next to this page shows it already.
    let isAlone: Bool
    let openGroup: (NetBirdGroup.ID) -> Void
    /// The key was deleted here.
    let close: () -> Void
    @State private var model: SetupKeyModel
    @State private var warning: ChangeWarning?
    @State private var position = ScrollPosition()

    init(
        id: SetupKey.ID, keys: SetupKeyStore, groups: GroupStore, session: ServerSession, isAlone: Bool,
        openGroup: @escaping (NetBirdGroup.ID) -> Void, close: @escaping () -> Void
    ) {
        self.keys = keys
        self.session = session
        self.isAlone = isAlone
        self.openGroup = openGroup
        self.close = close
        _model = State(initialValue: SetupKeyModel(id: id, keys: keys, groups: groups, session: session))
    }

    static let isGone = LocalizedStringResource("This setup key is gone", comment: "In place of a setup key's page, and in the form for its groups. It is not on the server any more.")
    static let isHidden = LocalizedStringResource("Someone deleted this setup key, or your NetBird user is not allowed to see it any more.", comment: "Sentence in place of the page of a setup key, below 'This setup key is gone'. Both are possible, the app does not know which.")
    static let isUnreadable = LocalizedStringResource("Someone deleted this setup key, or the server sent it in a way that Carnelian cannot read.", comment: "Sentence in place of the page of a setup key, below 'Carnelian does not find this setup key'. Both are possible, the app does not know which.")

    var body: some View {
        // The sheets hang on something that stays when the key goes.
        ZStack {
            if let key = model.key {
                page(key)
            } else if keys.list == nil {
                ProgressView()
            } else if !model.isDeleted, keys.list?.skipped != 0 {
                // It may be one of the entries that could not be read.
                MessageView(
                    symbol: "questionmark.circle",
                    title: LocalizedStringResource("Carnelian does not find this setup key", comment: "In place of a setup key's page, when the server sent entries that the app could not read."),
                    text: Self.isUnreadable
                )
            } else if !model.isDeleted {
                MessageView(
                    symbol: "questionmark.circle",
                    title: Self.isGone,
                    text: Self.isHidden
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
        .confirmChange(item: $warning)
        .sheet(item: $model.editing) { form in
            SetupKeyGroupsView(model: form) { model.finishEditing() }
        }
        // Not before the question is off the screen, it would be left without its page.
        .onChange(of: model.isDeleted && warning == nil) { if model.isDeleted, warning == nil { close() } }
        .showsReport(model.noticeCount, at: $position) { model.notice.map { [$0.title] + $0.sentences(SetupKeyRights(session)) } ?? [] }
        .task { await model.refresh() }
    }

    private func page(_ key: SetupKey) -> some View {
        Page(spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text(name: key.displayName)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                SetupKeyStatusLabel(key: key)
            }
            if let notice = model.notice {
                Notice {
                    Text(plain: notice.title)
                        .font(.headline)
                    let sentences = notice.sentences(SetupKeyRights(session))
                    ForEach(sentences.indices, id: \.self) { Text(plain: sentences[$0]) }
                    if let quote = notice.quote { Text(verbatim: quote) }
                }
            }
            if isAlone, let problem = keys.problem { NotLoaded(SetupKeysView.notLoaded, problem: problem) }
            if SetupKeyRights(session).changes, !key.isEditable {
                Notice {
                    Text("The server did not send everything about this setup key, so Carnelian cannot change it safely. Use the NetBird dashboard.", comment: "Notice on the page of a setup key that can only be shown or deleted.")
                }
            }
            values(key)
            groups
            actions
        }
        .scrollPosition($position)
        .refreshable { await model.refresh() }
        .toolbar {
            if model.offersEditing(session) {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await model.edit(session) } } label: {
                        Text("Edit", comment: "Button that opens the form for a peer, a user, a group, a policy or a setup key.")
                    }
                    .disabled(model.isPreparing)
                }
            }
        }
    }

    // MARK: Values

    private func values(_ key: SetupKey) -> some View {
        let rows: [(title: LocalizedStringResource, value: LocalizedStringResource)] = [
            (LocalizedStringResource("Type", comment: "Label on the page of a setup key. The value is One-off or Reusable."), key.typeText),
            (LocalizedStringResource("Uses", comment: "Label on the page of a setup key. A noun in the plural: the number of times the key was used. The value is for example '3 of 10'."), key.usesText),
            (LocalizedStringResource("Last used", comment: "Label of the time a setup key was last used."), key.lastUseText),
            (LocalizedStringResource("Expiry", comment: "Label on the page of a setup key. The value is a date or 'Never'."), key.expiryDateText),
            (Self.ephemeralTitle, onOff(key.isEphemeral)),
            (Self.labelsTitle, onOff(key.allowsExtraDNSLabels)),
            (LocalizedStringResource("Last changed", comment: "Label of the time a setup key was last changed."), key.updatedAt.map { .finished($0.formatted(date: .abbreviated, time: .shortened)) } ?? SetupKey.unknown),
        ]
        return Card {
            ForEach(rows.indices, id: \.self) { index in
                if index > 0 { RowSeparator() }
                ValueRow(title: rows[index].title, value: Text(plain: rows[index].value))
            }
        }
    }

    static let ephemeralTitle = LocalizedStringResource("Ephemeral peers", comment: "Setting of a setup key, as in the NetBird dashboard: peers that join with it are removed when they are offline for a while.")
    static let labelsTitle = LocalizedStringResource("Extra DNS labels", comment: "Additional DNS names of a peer, and the setting of a setup key that allows them, as in the NetBird dashboard. Example: a peer named 'nas' can also be found as 'files'.")

    private func onOff(_ value: Bool?) -> LocalizedStringResource {
        switch value {
        case true?: LocalizedStringResource("On", comment: "Value of a setting of a peer or a setup key such as 'SSH access', or the state of a policy or of one of its rules. Also the filter for such policies.")
        case false?: LocalizedStringResource("Off", comment: "Value of a setting of a peer or a setup key such as 'SSH access', or the state of a policy or of one of its rules. Also the filter for such policies.")
        case nil: SetupKey.unknown
        }
    }

    // MARK: Groups

    private var groups: some View {
        SettingsSection(
            title: UserView.groupsTitle,
            note: model.groupsNote
        ) {
            Card {
                if let groups = model.groups {
                    if groups.isEmpty {
                        RowLabel { Text("None", comment: "Stands in place of a list that is empty: the auto-assigned groups of a user or a setup key, or the posture checks, sources or destinations of a policy. Also for a policy without a description. These can have different genders, so a neutral form is fine.") }
                    }
                    ForEach(groups) { group in
                        if group != groups.first { RowSeparator() }
                        if group.isListed {
                            Button { openGroup(group.id) } label: { NavigationRow(title: Text(name: group.name)) }
                                .buttonStyle(.plain)
                        } else {
                            RowLabel { Text(name: group.name) }
                        }
                    }
                } else {
                    RowLabel { Text("Carnelian could not read these groups.", comment: "In place of the auto-assigned groups of a user or a setup key.") }
                }
            }
        }
    }

    // MARK: Actions

    @ViewBuilder private var actions: some View {
        let revokes = model.offersRevoking(session), deletes = model.offersDeleting(session)
        if revokes || deletes {
            Card {
                if revokes { ActionRow(SetupKeyQuestions.revokeTitle) { warning = model.revokeWarning(session) } }
                if revokes, deletes { RowSeparator() }
                if deletes { ActionRow(SetupKeyQuestions.deleteTitle) { warning = model.deleteWarning(session) } }
            }
            // The form would come while the question is still there.
            .disabled(model.isPreparing)
        }
    }
}

/// The form for the auto-assigned groups of a setup key.
private struct SetupKeyGroupsView: View {
    @Bindable var model: SetupKeyGroupsModel
    /// The form has nothing left to do.
    let finish: () -> Void

    private static let conflictTitle = LocalizedStringResource("Someone else changed this setup key", comment: "Title of a notice. Two people edited the same setup key.")
    static let note = LocalizedStringResource("Peers that are added with this key join these groups by themselves.", comment: "Note below the auto-assigned groups in the forms for a setup key.")

    var body: some View {
        FormShell(
            title: LocalizedStringResource("Edit groups", comment: "Title of the form for the auto-assigned groups of a setup key."),
            canSave: model.canSave, isSaving: model.isSaving, hasChanges: model.hasChanges, isDone: model.isDone,
            attemptCount: model.attemptCount, noticeCount: model.noticeCount, questionCount: 0, result: result, question: { nil }, warning: .constant(nil),
            // Not tied to the view: a lock takes it away, and a change goes on to its end.
            save: { Task { await model.save() } }, finish: finish
        ) {
            if model.hasNotice { notice }
            Text(name: model.original.displayName)
                .font(.title3.bold())
            if let conflict = model.conflict {
                ConflictSection(title: UserView.groupsTitle, mine: text(conflict.mine), theirs: text(conflict.theirs), keepsMine: model.keepsOwn) { model.keepsOwn = $0 }
            } else {
                if let note = model.skippedGroupsNote { Notice { Text(plain: note) } }
                SetupKeyGroupChoice(groups: model.groups, chosen: $model.chosen)
            }
        }
    }

    private func result() -> [LocalizedStringResource] {
        model.conflict == nil ? [model.noticeTitle] + (model.reason.map { [$0.text] } ?? []) : [Self.conflictTitle, model.noticeTitle, ConflictSection.advice]
    }

    private var notice: some View {
        Notice {
            let sentences = result()
            Text(plain: sentences[0])
                .font(.headline)
            ForEach(sentences.indices.dropFirst(), id: \.self) { Text(plain: sentences[$0]) }
            if let quote = model.reason?.quote { Text(verbatim: quote) }
        }
    }

    private func text(_ value: JSONValue?) -> Text {
        let names = model.groupNames(value)
        return names.isEmpty ? Text("Empty", comment: "In place of a value that is not there. It stands alone.") : Text(name: names.joined(separator: ", "))
    }
}

/// The auto-assigned groups in both forms for a setup key.
struct SetupKeyGroupChoice: View {
    let groups: [NetBirdGroup]
    @Binding var chosen: Set<NetBirdGroup.ID>

    var body: some View {
        SettingsSection(title: UserView.groupsTitle, note: SetupKeyGroupsView.note) {
            if groups.isEmpty {
                Card { RowLabel { Text("There is no group to choose.", comment: "In the form for a user or a setup key, in place of the groups. The group All cannot be chosen there.") } }
            } else {
                GroupPicker(groups: groups, chosen: $chosen)
            }
        }
    }
}
