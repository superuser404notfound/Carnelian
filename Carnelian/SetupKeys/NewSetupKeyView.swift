import NetBirdKit
import SwiftUI

/// The form for a new setup key, and in its place what came of it.
struct NewSetupKeyView: View {
    @Bindable var model: NewSetupKeyModel
    let session: ServerSession
    /// Closes everything and opens the page of the key.
    let finish: (SetupKey.ID) -> Void
    @Environment(\.dismiss) private var dismiss

    private static let nameTitle = LocalizedStringResource("Name", comment: "Label of the field with the name of a server, a peer, a group, a policy, a setup key, a service user or an access token. The name of a person has a text of its own.")
    private static let limitTitle = LocalizedStringResource("Usage limit", comment: "Label of the field for how often a new setup key can be used.")
    private static let daysTitle = LocalizedStringResource("Days until the setup key expires", comment: "Label of a number field.")

    var body: some View {
        switch model.ending {
        case .secret(let secret, let id)?: SecretPage(secret: secret, wayBack: secret.kind.wayBack(in: session)) { finish(id) }
        case .found(let keys)?: found(keys)
        case nil: form
        }
    }

    private func found(_ keys: [SetupKey]) -> some View {
        NavigationStack {
            Page {
                Heading(NewSetupKeyModel.mayExist)
                Text(plain: NewSetupKeyModel.foundText(keys, SetupKeyRights(session)))
                if keys.count == 1 {
                    WorkButton(LocalizedStringResource("Open the setup key", comment: "Button that opens the page of a setup key.")) { finish(keys[0].id) }
                } else {
                    Card {
                        ForEach(keys) { key in
                            if key.id != keys.first?.id { RowSeparator() }
                            Button { finish(key.id) } label: { SetupKeyRow(key: key, isSelected: false) }
                                .buttonStyle(.plain)
                        }
                    }
                }
            }
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar { DoneButton(action: dismiss.callAsFunction) }
        }
        .tint(Theme.accent)
        .onAppear { announce([NewSetupKeyModel.mayExist]) }
    }

    private var form: some View {
        FormShell(
            title: ShownSecret.Kind.setupKeyTitle, canSave: model.canSave, isSaving: model.isSaving, hasChanges: model.hasChanges, isDone: false,
            attemptCount: model.attemptCount, noticeCount: model.attemptCount, questionCount: 0,
            result: { [model.noticeTitle] + model.noticeSentences }, question: { nil }, warning: .constant(nil),
            // Not tied to the view: a lock takes it away, and a change goes on to its end.
            save: { Task { await model.save() } }, finish: {}
        ) {
            if model.hasNotice {
                Notice {
                    Text(plain: model.noticeTitle)
                        .font(.headline)
                    Sentences(texts: model.noticeSentences)
                    if let quote = model.quote { Text(verbatim: quote) }
                }
            }
            Field(Self.nameTitle) {
                TextField(text: $model.name) { Text(plain: Self.nameTitle) }
                    .autocorrectionDisabled()
                    .submitLabel(.done)
            }
            uses
            expiry
            if let risk = model.risk { Notice { Text(plain: risk) } }
            groups
            toggle(
                SetupKeyView.ephemeralTitle, isOn: $model.isEphemeral,
                note: LocalizedStringResource("NetBird removes peers that were added with this key once they are offline for more than 10 minutes.", comment: "Note below the switch 'Ephemeral peers' in the form for a new setup key.")
            )
            toggle(
                SetupKeyView.labelsTitle, isOn: $model.allowsExtraDNSLabels,
                note: LocalizedStringResource("Peers that are added with this key may bring further DNS names of their own.", comment: "Note below the switch 'Extra DNS labels' in the form for a new setup key.")
            )
        }
    }

    // MARK: Parts

    @ViewBuilder private var uses: some View {
        SettingsSection(title: LocalizedStringResource("Type", comment: "Label on the page of a setup key. The value is One-off or Reusable.")) {
            Card {
                ChoiceRow(isChosen: !model.isReusable) { model.isReusable = false } content: {
                    Text("One-off", comment: "Type of a setup key that works once, as in the NetBird dashboard. Do not translate.")
                    explanation(LocalizedStringResource("Adds one device.", comment: "Below the type One-off in the form for a new setup key."))
                }
                RowSeparator()
                ChoiceRow(isChosen: model.isReusable) { model.isReusable = true } content: {
                    Text("Reusable", comment: "Type of a setup key that works more than once, as in the NetBird dashboard. Do not translate.")
                    explanation(LocalizedStringResource("Adds several devices.", comment: "Below the type Reusable in the form for a new setup key."))
                }
            }
        }
        if model.isLimitOffered {
            VStack(alignment: .leading, spacing: 6) {
                Field(Self.limitTitle) {
                    TextField(text: $model.limitText) { Text(plain: Self.limitTitle) }
                        .keyboardType(.numberPad)
                }
                if model.isLimitWrong {
                    FieldHint(LocalizedStringResource("Enter a whole number from 1, or leave this empty.", comment: "Below the field for the usage limit of a new setup key."))
                } else {
                    explanation(LocalizedStringResource("Leave this empty for no limit.", comment: "Below the field for the usage limit of a new setup key."))
                }
            }
        }
    }

    @ViewBuilder private var expiry: some View {
        Card {
            Toggle(isOn: $model.neverExpires) { Text("Never expires", comment: "On a setup key, and the switch in the form for a new one.") }
                .padding(14)
        }
        if !model.neverExpires {
            VStack(alignment: .leading, spacing: 6) {
                Field(Self.daysTitle) {
                    TextField(value: $model.days, format: .number.grouping(.never)) { Text(plain: Self.daysTitle) }
                        .keyboardType(.numberPad)
                }
                if !model.hasRightDays {
                    FieldHint(LocalizedStringResource("Enter 1 to 365 days", comment: "Error title. Access tokens and setup keys can last 1 to 365 days."))
                }
            }
        }
    }

    @ViewBuilder private var groups: some View {
        if let groups = model.groups {
            SetupKeyGroupChoice(groups: groups, chosen: $model.autoGroupIDs)
        } else {
            Notice {
                Text("Carnelian could not read the groups, so you cannot choose any here.", comment: "In place of the auto-assigned groups in the form for a new setup key.")
            }
        }
    }

    private func toggle(_ title: LocalizedStringResource, isOn: Binding<Bool>, note: LocalizedStringResource) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Card {
                Toggle(isOn: isOn) { Text(plain: title) }
                    .padding(14)
            }
            explanation(note)
                .padding(.horizontal, 14)
        }
    }

    private func explanation(_ text: LocalizedStringResource) -> some View {
        Text(plain: text)
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryInk)
    }
}
