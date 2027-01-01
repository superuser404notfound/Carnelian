import NetBirdKit
import SwiftUI

/// The form for a user.
struct UserEditView: View {
    @Bindable var model: UserEditModel
    /// The form has nothing left to do.
    let finish: () -> Void
    @State private var warning: ChangeWarning?

    private static let conflictTitle = LocalizedStringResource("Someone else changed this user", comment: "Title of a notice. Two people edited the same user.")

    var body: some View {
        FormShell(
            title: LocalizedStringResource("Edit user", comment: "Title of the form for a user. 'User' is an ordinary word here, translate it."),
            canSave: model.canSave, isSaving: model.isSaving, hasChanges: model.hasChanges, isDone: model.report != nil,
            attemptCount: model.attemptCount, noticeCount: model.noticeCount,
            questionCount: model.questionCount, result: result, question: model.warning, warning: $warning, save: save, finish: finish
        ) {
            if model.hasNotice { notice }
            if model.conflicts.isEmpty {
                // Two people can have the same name, and the page behind the form is covered.
                VStack(alignment: .leading, spacing: 4) {
                    Text(name: model.original.displayName)
                        .font(.title3.bold())
                    if let email = model.original.email, !email.isEmpty, email != model.original.displayName {
                        Text(name: email)
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondaryInk)
                    }
                }
                role
                groups
            } else {
                ForEach(model.conflicts, id: \.field) { conflict in
                    ConflictSection(
                        title: conflict.field == "role" ? UserView.roleTitle : UserView.groupsTitle, mine: text(conflict.mine), theirs: text(conflict.theirs),
                        keepsMine: model.keepsOwn[conflict.field]
                    ) { model.keepsOwn[conflict.field] = $0 }
                }
            }
        }
    }

    private func result() -> [LocalizedStringResource] {
        let sentences = model.conflicts.isEmpty ? [model.noticeTitle] : [Self.conflictTitle, model.noticeTitle, ConflictSection.advice]
        return sentences + (model.reason.map { [$0.text] } ?? [])
    }

    private func save() {
        model.resolve()
        if let question = model.warning() {
            warning = question
        } else {
            // Not tied to the view: a lock takes it away, and a change goes on to its end.
            Task { await model.save() }
        }
    }

    private var notice: some View {
        Notice {
            if model.conflicts.isEmpty {
                Text(plain: model.noticeTitle)
                    .font(.headline)
            } else {
                Text(plain: Self.conflictTitle)
                    .font(.headline)
                Text(plain: model.noticeTitle)
                Text(plain: ConflictSection.advice)
            }
            if let reason = model.reason {
                Text(plain: reason.text)
                if let quote = reason.quote { Text(verbatim: quote) }
            }
        }
    }

    private func text(_ value: JSONValue?) -> Text {
        switch value {
        case .string(let role)?: return Text(plain: UserRole.title(role))
        case .array(let ids)?:
            let names = model.groupNames(Set(ids.compactMap { if case .string(let id) = $0 { id } else { nil } }))
            return names.isEmpty ? Text("Empty", comment: "In place of a value that is not there. It stands alone.") : Text(name: names.joined(separator: ", "))
        default: return Text("Empty", comment: "In place of a value that is not there. It stands alone.")
        }
    }

    // MARK: Role

    @ViewBuilder private var role: some View {
        let roles = model.roles
        SettingsSection(
            title: UserView.roleTitle,
            note: model.isOwnUser ? LocalizedStringResource("You cannot change your own role.", comment: "Note below the role in the form for the own user.") : nil
        ) {
            Card {
                if roles.isEmpty {
                    RowLabel { Text(plain: UserRole.title(model.role)) }
                }
                ForEach(roles, id: \.self) { role in
                    if role != roles.first { RowSeparator() }
                    ChoiceRow(isChosen: model.role == role) { model.role = role } content: { Text(plain: UserRole.title(role)) }
                }
            }
        }
    }

    // MARK: Groups

    @ViewBuilder private var groups: some View {
        if let groups = model.groups {
            if let note = model.skippedGroupsNote {
                Notice { Text(plain: note) }
            }
            if model.keepsAll {
                Notice {
                    if model.badGroupIDs.isEmpty {
                        Text("This user has the auto-assigned group All, and Carnelian leaves it as it is. The server may refuse every change to the user because of it.", comment: "Notice in the form for a user. 'All' is the name of a NetBird group, do not translate it.")
                    } else {
                        Text("This user has the auto-assigned group All. The server may refuse every change to the user because of it.", comment: "Notice in the form for a user, above the switch that removes the group. 'All' is the name of a NetBird group, do not translate it.")
                    }
                }
            }
            if model.unknownGroupCount > 0 {
                Notice {
                    if model.badGroupIDs.isEmpty {
                        Text("Carnelian does not find \(model.unknownGroupCount) groups of this user in the list and leaves them as they are. The server may refuse every change to the user because of that.", comment: "Notice in the form for a user. The placeholder is a number of auto-assigned groups.")
                    } else {
                        Text("Carnelian does not find \(model.unknownGroupCount) groups of this user in the list. The server may refuse every change to the user because of that.", comment: "Notice in the form for a user, above the switch that removes these groups. The placeholder is a number of auto-assigned groups.")
                    }
                }
            }
            if !model.badGroupIDs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Card {
                        Toggle(isOn: $model.removesBadGroups) {
                            Text("Remove \(model.badGroupIDs.count) groups that the server does not accept", comment: "Switch in the form for a user, below the notices about these groups. The placeholder is a number of auto-assigned groups.")
                        }
                        .padding(14)
                    }
                    Group {
                        Text(name: model.badGroupNames.joined(separator: ", "))
                        if model.showsBadGroupID { Text(plain: UserView.unnamedGroups) }
                    }
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryInk)
                    .padding(.horizontal, 14)
                }
            }
            SettingsSection(
                title: UserView.groupsTitle,
                note: LocalizedStringResource("New peers of this user join these groups by themselves.", comment: "Note below the auto-assigned groups in the form for a user.")
            ) {
                if groups.isEmpty {
                    Card { RowLabel { Text("There is no group to choose.", comment: "In the form for a user or a setup key, in place of the groups. The group All cannot be chosen there.") } }
                } else {
                    GroupPicker(groups: groups, chosen: $model.autoGroupIDs)
                }
            }
        } else {
            Notice {
                Text("Carnelian could not read the groups, so you cannot change the auto-assigned ones here. They stay as they are.", comment: "In place of the groups in the form for a user.")
                if let problem = model.groupsProblem {
                    let text = ErrorText(problem)
                    Text(plain: text.advice)
                    if let quote = text.quote { Text(verbatim: quote) }
                }
            }
        }
    }
}
