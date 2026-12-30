import NetBirdKit
import SwiftUI

/// The form for a policy, new or not.
struct PolicyEditView: View {
    @Bindable var model: PolicyEditModel
    /// The form has nothing left to do. With the policy to open.
    let finish: (Policy.ID?) -> Void
    @State private var warning: ChangeWarning?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let policies = Self.found(model.ending, isAsking: warning != nil) { found(policies) } else { form }
    }

    /// Those to show in place of the form. Not while the question is on top, or it would lose its page.
    static func found(_ ending: PolicyEditModel.Ending?, isAsking: Bool) -> [Policy]? {
        if !isAsking, case .found(let policies)? = ending { policies } else { nil }
    }

    /// The form can go. With policies that may be the new one it only gives way to them.
    static func isDone(_ ending: PolicyEditModel.Ending?) -> Bool { ending != nil && found(ending, isAsking: false) == nil }

    private func found(_ policies: [Policy]) -> some View {
        let sentences = model.foundSentences(policies)
        return NavigationStack {
            Page {
                Heading(PolicyEditModel.mayExist)
                ForEach(sentences.indices, id: \.self) { Text(plain: sentences[$0]) }
                if policies.count == 1 {
                    WorkButton(LocalizedStringResource("Open the policy", comment: "Button that opens the page of a policy.")) { finish(policies[0].id) }
                } else {
                    Card {
                        ForEach(policies) { policy in
                            if policy.id != policies.first?.id { RowSeparator() }
                            Button { finish(policy.id) } label: { PolicyRow(policy: policy, names: model.names, isSelected: false) }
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
        .onAppear { announce([PolicyEditModel.mayExist]) }
    }

    private var savedID: Policy.ID? { if case .saved(let id)? = model.ending { id } else { nil } }

    private var form: some View {
        FormShell(
            title: model.isNew ? PoliciesView.newTitle : LocalizedStringResource("Edit policy", comment: "Title of the form for a policy. 'Policy' is a NetBird term."),
            canSave: model.canSave, isSaving: model.isSaving, hasChanges: model.hasChanges, isDone: Self.isDone(model.ending),
            attemptCount: model.attemptCount, noticeCount: model.attemptCount, questionCount: model.questionCount,
            result: { [model.noticeTitle] + model.noticeSentences }, question: { model.question }, warning: $warning,
            // Not tied to the view: a lock takes it away, and a change goes on to its end.
            save: { Task { await model.save() } }, finish: { finish(savedID) }
        ) {
            if model.hasNotice {
                Notice {
                    Text(plain: model.noticeTitle)
                        .font(.headline)
                    Sentences(texts: model.noticeSentences)
                    if let quote = model.quote { Text(verbatim: quote) }
                }
            }
            if model.conflicts.isEmpty {
                fields
            } else {
                ForEach(model.conflicts) { conflict in
                    ConflictSection(
                        title: conflict.title, mineTitle: LocalizedStringResource("In this form", comment: "Above one of two values to choose from. It is what the user has in the form, also if they did not change it."),
                        mine: Text(plain: conflict.mine), theirs: Text(plain: conflict.theirs), keepsMine: model.keepsOwn[conflict.id]
                    ) { model.keepsOwn[conflict.id] = $0 }
                }
            }
        }
    }

    @ViewBuilder private var fields: some View {
        if model.action != "accept" {
            SettingsSection(title: PolicyText.effectTitle, note: LocalizedStringResource("Carnelian does not change this.", comment: "In the form for a policy, below its effect if that is not 'Allows'.")) {
                Card { RowLabel { Text(plain: PolicyText.effect(model.action)) } }
            }
        }
        protocols
        ForEach(PolicyNames.End.allCases, id: \.self) { side($0) }
        direction
        if model.showsPorts { PortsField(text: $model.portsText, problem: model.portsProblem, note: model.portsNote) }
        if model.showsSSH { SSHAccessView(model: model) }
        checks
        name
        Field(PolicyText.descriptionTitle) {
            TextField(text: $model.description, axis: .vertical) { Text(plain: PolicyText.descriptionTitle) }
        }
        Card {
            Toggle(isOn: $model.isEnabled) { Text("Policy is on", comment: "Switch in the form for a policy. 'Policy' is a NetBird term.") }
                .padding(14)
        }
    }

    // MARK: Traffic

    private var protocols: some View {
        SettingsSection(title: PolicyText.protocolLabel) {
            Card {
                ForEach(PolicyText.knownProtocols, id: \.self) { name in
                    if name != PolicyText.knownProtocols.first { RowSeparator() }
                    ChoiceRow(isChosen: model.protocolName == name) { model.choose(protocol: name) } content: { Text(plain: PolicyText.protocolTitle(name)) }
                }
            }
        }
    }

    private var direction: some View {
        SettingsSection(title: PolicyText.directionTitle) {
            Card {
                ForEach([true, false], id: \.self) { isBothWays in
                    if !isBothWays { RowSeparator() }
                    ChoiceRow(isChosen: model.isBidirectional == isBothWays) { model.isBidirectional = isBothWays } content: { Text(plain: PolicyText.direction(isBothWays)) }
                }
            }
        }
    }

    // MARK: Sides

    @ViewBuilder private func side(_ end: PolicyNames.End) -> some View {
        let side = model.side(end), kinds = model.kinds(end), isSource = end == .source
        VStack(alignment: .leading, spacing: 12) {
            SettingsSection(title: PolicyText.sideTitle(end)) {
                if kinds.count > 1 {
                    Card {
                        ForEach(kinds.indices, id: \.self) { index in
                            if index > 0 { RowSeparator() }
                            ChoiceRow(isChosen: side.kind == kinds[index]) { model.choose(kinds[index], end) } content: { kind(kinds[index], side.other) }
                        }
                    }
                }
            }
            if isSource, let name = model.droppedSource {
                FieldHint(LocalizedStringResource("SSH access needs groups as the source, so “\(name.withBreakPoints)” is not chosen any more.", comment: "In the form for a policy, after the protocol became NetBird SSH. The placeholder is the name of a peer."))
            } else if isSource, model.showsSSH {
                FormExplanation(LocalizedStringResource("SSH access needs groups as the source.", comment: "In the form for a policy for NetBird SSH, above its source groups."))
                    .padding(.horizontal, 14)
            }
            switch side.kind {
            case .groups:
                list(model.hasGroupList, model.groupsNote, LocalizedStringResource("Carnelian could not read the groups. You only see those that this policy has.", comment: "In the form for a policy, above its groups."))
                PolicyChoiceList(choices: model.groupChoices(end), search: LocalizedStringResource("Search groups", comment: "In the search field above the groups in the form for a policy."), isChosen: { side.groupIDs.contains($0) }) { model.toggle(group: $0, end) }
            case .peer:
                list(model.hasPeerList, model.peersNote, LocalizedStringResource("Carnelian could not read the peers. You only see the one that this policy has.", comment: "In the form for a policy, above the peer that is chosen."))
                PolicyChoiceList(choices: model.peerChoices(end), search: LocalizedStringResource("Search name or address", comment: "In the search field above the peers in the form for a group or a policy."), isChosen: { side.peerID == $0 }) { model.choose(peer: $0, end) }
            case .other: EmptyView()
            }
            if model.hasChanges, model.problems.contains(isSource ? .noSource : .noDestination) {
                FieldHint(isSource
                    ? LocalizedStringResource("Choose at least one source.", comment: "In the form for a policy, as long as nobody is on this side.")
                    : LocalizedStringResource("Choose at least one destination.", comment: "In the form for a policy, as long as nobody is on this side."))
            }
            if isSource, !model.droppedSSH.isEmpty {
                let names = model.droppedSSH.values.sorted().map(\.withBreakPoints).joined(separator: ", ")
                FieldHint(LocalizedStringResource("The SSH users for \(names) went with the group.", comment: "In the form for a policy, after a source group was taken away. The placeholder is one or more names of groups."))
            }
        }
    }

    @ViewBuilder private func kind(_ kind: PolicyEditModel.Kind, _ other: Resource?) -> some View {
        switch kind {
        case .groups: Text(plain: Area.groups.title)
        case .peer: Text("One peer", comment: "Choice in the form for a policy: a side is a single device instead of groups. 'Peer' is a NetBird term.")
        case .other:
            Text(plain: PolicyText.kind(.resource(other?.type)) ?? SetupKey.unknown)
            if let other { Text(name: other.id).font(.subheadline).foregroundStyle(Theme.secondaryInk) }
        }
    }

    @ViewBuilder private func list(_ isThere: Bool, _ note: LocalizedStringResource?, _ missing: LocalizedStringResource) -> some View {
        if !isThere { Notice { Text(plain: missing) } } else if let note { Notice { Text(plain: note) } }
    }

    // MARK: The rest

    private var checks: some View {
        SettingsSection(title: PolicyText.checksTitle) {
            list(model.canChooseChecks, model.checksNote, LocalizedStringResource("Carnelian could not read the posture checks, so you cannot choose any here. Those that the policy has stay.", comment: "In the form for a policy. 'Posture checks' is a NetBird term."))
            if model.canChooseChecks {
                PolicyChoiceList(choices: model.checkChoices, search: LocalizedStringResource("Search posture checks", comment: "In the search field above the posture checks in the form for a policy. 'Posture checks' is a NetBird term."), isChosen: model.checkIDs.contains) { id in
                    if model.checkIDs.contains(id) { model.checkIDs.remove(id) } else { model.checkIDs.insert(id) }
                }
            }
        }
    }

    private var name: some View {
        VStack(alignment: .leading, spacing: 6) {
            Field(PolicyText.nameTitle) {
                TextField(text: $model.name) { Text(plain: PolicyText.nameTitle) }
                    .autocorrectionDisabled()
                    .submitLabel(.done)
            }
            if model.hasChanges, model.problems.contains(.noName) { FieldHint(LocalizedStringResource("A policy needs a name.", comment: "Below the empty name field of a policy.")) }
        }
    }
}

/// Entries to choose from, with a search if there are many.
private struct PolicyChoiceList: View {
    let choices: [PolicyEditModel.Choice]
    let search: LocalizedStringResource
    let isChosen: (String) -> Bool
    let choose: (String) -> Void
    @State private var text = ""

    var body: some View {
        let words = text.split(whereSeparator: \.isWhitespace)
        let visible = choices.filter { choice in words.allSatisfy { word in [choice.name, choice.detail ?? ""].contains { $0.localizedStandardContains(word) } } }
        VStack(spacing: 12) {
            if choices.count > 10 || !text.isEmpty { SearchField(search, text: $text) }
            Card {
                if visible.isEmpty {
                    RowLabel { Text(plain: choices.isEmpty ? PolicyText.none : LocalizedStringResource("Nothing matches", comment: "In place of a list to choose from, when the search finds none.")) }
                }
                // Lazy, a network can have thousands of peers.
                LazyVStack(spacing: 0) {
                    ForEach(visible) { choice in
                        if choice.id != visible.first?.id { RowSeparator() }
                        ChoiceRow(isChosen: isChosen(choice.id)) { choose(choice.id) } content: {
                            Text(name: choice.name)
                            if let detail = choice.detail { Text(name: detail).font(.subheadline).foregroundStyle(Theme.secondaryInk) }
                            if !choice.isListed {
                                FormExplanation(LocalizedStringResource("Not in the list of the server", comment: "Below a group, a peer or a posture check in the form for a policy. The policy names it, but the list does not have it."))
                            }
                        }
                    }
                }
            }
        }
    }
}
