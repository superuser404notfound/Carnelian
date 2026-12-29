import NetBirdKit
import SwiftUI

/// The form for a group, new or not.
struct GroupEditView: View {
    @Bindable var model: GroupEditModel
    /// The form has nothing left to do.
    let finish: () -> Void
    @State private var search = ""
    @State private var warning: ChangeWarning?
    @Environment(\.dismiss) private var dismiss

    private static let conflictTitle = LocalizedStringResource("Someone else renamed this group", comment: "Title of a notice. Two people changed the name of the same group.")
    private static let nameTitle = LocalizedStringResource("Name", comment: "Label of the field with the name of a server, a peer or a group.")

    var body: some View {
        NavigationStack {
            FormPage(noticeCount: model.noticeCount) {
                if model.hasNotice { notice }
                if let theirs = model.otherName {
                    ConflictSection(title: Self.nameTitle, mine: Text(name: model.name), theirs: Text(name: theirs), keepsMine: model.keepsOwnName) { model.keepsOwnName = $0 }
                    if model.keepsOwnName == true, let problem = model.nameProblem { hint(problem) }
                } else {
                    name
                    members
                }
            }
            .disabled(model.isSaving)
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .navigationTitle(
                model.isNew
                    ? Text("New group", comment: "Title of the form for a new group, and the button that opens it. 'Group' is a NetBird term.")
                    : Text("Edit group", comment: "Title of the form for a group. 'Group' is a NetBird term.")
            )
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
                            Text("Save", comment: "Button that saves a form.")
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
        .onChange(of: model.attemptCount) {
            var sentences = model.otherName == nil ? [model.noticeTitle] + model.noticeSentences : [Self.conflictTitle, model.noticeTitle, ConflictSection.advice]
            if let problem = model.problem { sentences.append(ErrorText(problem).advice) }
            AccessibilityNotification.Announcement(sentences.map { String(localized: $0) }.joined(separator: " ")).post()
        }
    }

    private func save() {
        model.resolve()
        guard model.nameProblem == nil else { return }
        if let question = model.warning() {
            warning = question
        } else {
            // Not tied to the view: a lock takes it away, and a change goes on to its end.
            Task { await model.save() }
        }
    }

    private var notice: some View {
        Notice {
            if model.otherName != nil {
                Text(plain: Self.conflictTitle)
                    .font(.headline)
                Text(plain: model.noticeTitle)
                Text(plain: ConflictSection.advice)
            } else {
                Text(plain: model.noticeTitle)
                    .font(.headline)
                ForEach(model.noticeSentences.indices, id: \.self) { Text(plain: model.noticeSentences[$0]) }
                if let text = model.problem.map(ErrorText.init) {
                    Text(plain: text.advice)
                    if let quote = text.quote { Text(verbatim: quote) }
                }
            }
        }
    }

    // MARK: Name

    @ViewBuilder private var name: some View {
        if model.keepsName {
            SettingsSection(
                title: Self.nameTitle,
                note: LocalizedStringResource("This group does not come from NetBird itself, so its name stays as it is.", comment: "Note below the name in the form for a group that comes from the login or an integration.")
            ) {
                Card { RowLabel { Text(name: model.name) } }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Field(Self.nameTitle) {
                    TextField(text: $model.name) { Text(plain: Self.nameTitle) }
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.done)
                }
                // Not already when an empty form opens.
                if model.hasChanges, let problem = model.nameProblem { hint(problem) }
            }
        }
    }

    private func hint(_ problem: GroupEditModel.NameProblem) -> some View {
        let text = switch problem {
        case .empty: LocalizedStringResource("A group needs a name.", comment: "Below the empty name field of a group.")
        case .taken: LocalizedStringResource("Another group has this name already.", comment: "Below the name field of a group.")
        }
        return Text(plain: text)
            .font(.subheadline)
            .foregroundStyle(Theme.accent)
    }

    // MARK: Members

    @ViewBuilder private var members: some View {
        if !model.knowsPeers {
            Notice {
                Text("Carnelian could not read the peers of this network, so you cannot add any here.", comment: "In the form for a group, above the peers that are in it already.")
                if let problem = model.peersProblem {
                    let text = ErrorText(problem)
                    Text(plain: text.advice)
                    if let quote = text.quote { Text(verbatim: quote) }
                }
            }
        }
        if let note = model.skippedPeersNote {
            Notice { Text(plain: note) }
        }
        if !model.candidates.isEmpty {
            let words = search.split(whereSeparator: \.isWhitespace)
            let visible = model.candidates.filter { member in
                words.allSatisfy { word in [member.name, member.address ?? ""].contains { $0.localizedStandardContains(word) } }
            }
            SettingsSection(title: Area.peers.title) {
                VStack(spacing: 12) {
                    SearchField(LocalizedStringResource("Search name or address", comment: "In the search field above the peers in the form for a group."), text: $search)
                    if visible.isEmpty {
                        Text("No peer matches", comment: "In place of the list of peers, when the search or the filter finds none.")
                            .font(.headline)
                            .padding(.top, 12)
                    } else {
                        Card {
                            // Lazy, a network can have thousands of peers.
                            LazyVStack(spacing: 0) {
                                ForEach(visible) { member in
                                    if member.id != visible.first?.id { RowSeparator() }
                                    choice(member)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func choice(_ member: GroupMember) -> some View {
        let isChosen = model.memberIDs.contains(member.id)
        return ChoiceRow(isChosen: isChosen) {
            if isChosen { model.memberIDs.remove(member.id) } else { model.memberIDs.insert(member.id) }
        } content: {
            Text(name: member.name)
            if let address = member.address, !address.isEmpty {
                Text(name: address)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryInk)
            }
        }
    }
}
