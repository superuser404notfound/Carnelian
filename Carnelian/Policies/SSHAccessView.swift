import NetBirdKit
import SwiftUI

/// Who may sign in from one source group.
enum SSHUsers: Equatable {
    case any
    /// As typed, with commas in between.
    case only(String)

    /// Empty is any user. Nil if none is typed, so that never becomes any user by itself.
    var names: [String]? {
        guard case .only(let text) = self else { return [] }
        var names: [String] = []
        for name in text.split(whereSeparator: { $0.isListComma || $0.isNewline }).map({ $0.trimmingCharacters(in: .whitespaces) }) where !name.isEmpty && !names.contains(name) {
            names.append(name)
        }
        return names.isEmpty ? nil : names
    }
}

/// The SSH part of the form for a policy.
struct SSHAccessView: View {
    @Bindable var model: PolicyEditModel

    private static let usersTitle = LocalizedStringResource("User names on the target", comment: "Label of the field with the names of the users that a group may sign in as by SSH.")

    var body: some View {
        SettingsSection(title: PolicyText.sshTitle) {
            Card {
                ChoiceRow(isChosen: !model.isLimited) { model.isLimited = false } content: {
                    Text(plain: PolicyText.fullAccess)
                    if let note = model.fullAccessNote { FormExplanation(note) }
                }
                RowSeparator()
                ChoiceRow(isChosen: model.isLimited) { model.isLimited = true } content: {
                    Text("Limited access", comment: "SSH access of a policy that lets each source group sign in only as certain users.")
                    FormExplanation(LocalizedStringResource("You choose for each source group.", comment: "Below 'Limited access' in the form for a policy. It is about the users that a group may sign in as."))
                }
            }
        }
        if model.isLimited {
            let groups = model.sourceGroups
            if groups.isEmpty {
                FieldHint(LocalizedStringResource("Choose the source groups first.", comment: "In the form for a policy with limited SSH access, as long as no source group is chosen."))
            }
            ForEach(groups) { group in users(of: group) }
            if !groups.isEmpty {
                FormExplanation(LocalizedStringResource("These are local users on the target device, not NetBird users. Separate several names with commas.", comment: "Below the fields for the SSH users in the form for a policy."))
                    .padding(.horizontal, 14)
            }
        }
    }

    private func users(of group: PolicyEditModel.Choice) -> some View {
        let users = model.sshUsers[group.id], title = LocalizedStringResource("SSH users for \(group.name.withBreakPoints)", comment: "Heading in the form for a policy with SSH access. The placeholder is the name of a source group. Below it one chooses as which users of the target device this group may sign in: 'Any user on the target' or 'Only certain users'.")
        return VStack(alignment: .leading, spacing: 8) {
            SettingsSection(title: title) {
                Card {
                    ChoiceRow(isChosen: users == .any) { model.setUsers(.any, for: group.id) } content: {
                        Text("Any user on the target", comment: "Choice in the form for a policy: a group may sign in by SSH as every user of the target device.")
                    }
                    RowSeparator()
                    ChoiceRow(isChosen: users.map { $0 != .any } ?? false) { if case .only? = users {} else { model.setUsers(.only(""), for: group.id) } } content: {
                        Text("Only certain users", comment: "Choice in the form for a policy: a group may sign in by SSH only as the users that are named below.")
                    }
                }
            }
            if case .only(let text)? = users {
                Field(Self.usersTitle) {
                    TextField(text: Binding { text } set: { model.setUsers(.only($0), for: group.id) }) { Text(plain: Self.usersTitle) }
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.done)
                }
            }
            if users == nil {
                FieldHint(LocalizedStringResource("Choose who this group may sign in as.", comment: "Below the choices for a source group in the form for a policy with SSH access."))
            } else if users?.names == nil {
                FieldHint(LocalizedStringResource("Enter at least one name, or choose “Any user on the target”.", comment: "Below the empty field for the SSH users of a source group."))
            }
        }
    }
}
