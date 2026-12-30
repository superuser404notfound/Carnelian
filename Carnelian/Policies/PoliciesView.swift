import NetBirdKit
import SwiftUI

struct PoliciesView: View {
    let policies: PolicyStore
    let groups: GroupStore
    let peers: PeerStore
    /// Not kept in the model: read-only mode can change while the list is open.
    let session: ServerSession
    @Binding var filter: PolicyFilter
    let selected: Policy.ID?
    /// On the iPhone the list already exists behind the menu, and stays behind an open policy.
    let isCovered: Bool
    let open: (Policy.ID) -> Void
    /// Also if the filter would hide it.
    let openNew: (Policy.ID) -> Void
    @State private var model: PolicyModel
    @State private var new: PolicyFormSheet
    @State private var position = ScrollPosition()

    static let newTitle = LocalizedStringResource("New policy", comment: "Button that opens the form for a new policy, and its title. 'Policy' is a NetBird term.")
    static let notLoaded = LocalizedStringResource("Policies not loaded", comment: "Title of a notice. The reason follows. 'Policies' is a NetBird term.")

    init(
        policies: PolicyStore, groups: GroupStore, peers: PeerStore, session: ServerSession, filter: Binding<PolicyFilter>, selected: Policy.ID?, isCovered: Bool,
        open: @escaping (Policy.ID) -> Void, openNew: @escaping (Policy.ID) -> Void
    ) {
        self.policies = policies
        self.groups = groups
        self.peers = peers
        self.session = session
        _filter = filter
        self.selected = selected
        self.isCovered = isCovered
        self.open = open
        self.openNew = openNew
        let model = PolicyModel(policies: policies, groups: groups, peers: peers, session: session), sheet = PolicyFormSheet(policies: policies, groups: groups, peers: peers)
        sheet.takeTurns(with: model)
        _model = State(initialValue: model)
        _new = State(initialValue: sheet)
    }

    var body: some View {
        // The question hangs on something that stays when the list comes or goes.
        ZStack {
            if let list = policies.list {
                page(PolicyListModel(list: list, filter: filter, names: model.names))
            } else if let problem = policies.problem, !policies.isLoading {
                ErrorView(error: problem) { Task { await policies.load() } }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(Text(plain: Area.policies.title))
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
        .confirmChange(item: $model.question)
        .toolbar {
            if new.offersNew(session) {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await new.startNew(session) } } label: {
                        Label { Text(plain: Self.newTitle) } icon: { Image(systemName: "plus") }
                    }
                    .disabled(new.isPreparing || model.isWorking)
                }
            }
        }
        .sheet(item: $new.form) { form in
            PolicyEditView(model: form) { id in
                new.form = nil
                if let id { openNew(id) }
            }
        }
        .onAppear(perform: model.appeared)
        .onDisappear(perform: model.disappeared)
        .showsReport(model.noticeCount, at: $position) { model.notice.map { [$0.title] + $0.sentences } ?? [] }
        .showsReport(policies.lost.noticeCount, at: $position) { lost.flatMap(\.self) }
    }

    /// Titles, each with its sentences.
    private var lost: [[LocalizedStringResource]] {
        let found = policies.lostPolicies.map(\.displayName.withBreakPoints).joined(separator: ", ")
        return (found.isEmpty ? [] : [[
            LocalizedStringResource("A new policy was not confirmed", comment: "Title of a notice above the list of policies. The server made a policy, but the app did not get the answer."),
            LocalizedStringResource("This may be the one: \(found). Open it and check what it allows.", comment: "Below 'A new policy was not confirmed'. The placeholder is one or more names of policies."),
        ]]) + (NewSetupKeySheet.text(policies.lost.finding).map { [[PolicyEditModel.mayExist, $0]] } ?? [])
    }

    private func page(_ model: PolicyListModel) -> some View {
        let visible = model.visible
        return Page {
            SearchField(LocalizedStringResource("Search by name or group", comment: "In the search field above the list of policies."), text: $filter.text)
            StatusFilterBar(
                all: LocalizedStringResource("All", comment: "Filter that shows every entry of a list. Not the NetBird group of the same name."),
                statuses: PolicyFilter.Status.allCases, chosen: $filter.status, isCovered: isCovered, title: { ($0 == .on).title }, count: model.count
            ) { EmptyView() }
            if let notice = self.model.notice { PolicyNoticeView(notice: notice) }
            let lost = lost
            ForEach(lost.indices, id: \.self) { ReportNotice(title: lost[$0][0], sentences: Array(lost[$0].dropFirst())) }
            if let problem = policies.problem { NotLoaded(Self.notLoaded, problem: problem) }
            if let note = model.list.skippedNote {
                Notice { Text(plain: note) }
            }
            if visible.isEmpty {
                nothing(model.list)
            } else {
                Card {
                    LazyVStack(spacing: 0) {
                        ForEach(visible) { policy in
                            if policy.id != visible.first?.id { RowSeparator() }
                            row(policy, model.names)
                        }
                    }
                }
            }
        }
        .scrollPosition($position)
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await self.model.refresh() }
    }

    @ViewBuilder private func nothing(_ list: ModelList<Policy>) -> some View {
        if !list.items.isEmpty {
            VStack(spacing: 8) {
                Text("No policy matches", comment: "In place of the list of policies, when the search or the filter finds none.")
                    .font(.headline)
                PlainButton(LocalizedStringResource("Show all policies", comment: "Button that clears the search and the filter.")) { filter = PolicyFilter() }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 32)
        } else if list.saysThereIsNone {
            Text("There are no policies in this network yet.", comment: "In place of the list of policies. 'Policy' is a NetBird term.")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ policy: Policy, _ names: PolicyNames) -> some View {
        HStack(spacing: 0) {
            Button { open(policy.id) } label: { PolicyRow(policy: policy, names: names, isSelected: policy.id == selected) }
                .buttonStyle(.plain)
                .accessibilityAddTraits(policy.id == selected ? .isSelected : [])
            menu(policy)
        }
        .background(policy.id == selected ? Theme.soft : .clear)
    }

    @ViewBuilder private func menu(_ policy: Policy) -> some View {
        let act = model.offeredSwitch(policy, session), deletes = model.offersDeleting(session)
        if act != nil || deletes {
            Menu {
                if let act {
                    Button { Task { await model.switchPolicy(policy.id, act, session) } } label: { Text(plain: PolicyQuestions.actionTitle(act)) }
                }
                if deletes {
                    Button(role: .destructive) { Task { await model.askToDelete(policy.id, session) } } label: { Text(plain: PolicyQuestions.actionTitle(.delete)) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(Theme.accent)
                    .frame(minWidth: 44, maxHeight: .infinity)
                    .padding(.trailing, 6)
                    .contentShape(.rect)
            }
            .disabled(model.isWorking || new.isPreparing)
            .accessibilityLabel(Text(plain: LocalizedStringResource("Actions for \(PolicyText.name(policy))", comment: "VoiceOver label of the menu on a policy in the list. The placeholder is its name.")))
        }
    }
}

extension ModelList {
    /// Entries that could not be read are there too.
    var saysThereIsNone: Bool { items.isEmpty && skipped == 0 }
}

struct PolicyRow: View {
    let policy: Policy
    let names: PolicyNames
    let isSelected: Bool

    var body: some View {
        RowLabel {
            VStack(alignment: .leading, spacing: 4) {
                Text(name: policy.displayName)
                    .fontWeight(.medium)
                    .foregroundStyle(isSelected ? Theme.accent : Theme.ink)
                if let rules = policy.rules, let rule = rules.first {
                    if rules.count == 1 {
                        detail(PolicyText.fromTo(policy, names))
                        detail(PolicyText.summary(rule))
                    } else {
                        detail(LocalizedStringResource("\(rules.count) rules", comment: "On a policy in the list, if it has more than one rule. The placeholder is their number."))
                    }
                } else {
                    detail(PolicyView.noRules)
                }
                PolicyStatusLabel(isOn: policy.isOn)
            }
            // The lazy stack offers less height than large texts need, and they were cut off instead of wrapped.
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func detail(_ text: LocalizedStringResource) -> some View {
        Text(plain: text)
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryInk)
    }
}

struct PolicyStatusLabel: View {
    /// Nil if unknown.
    let isOn: Bool?

    var body: some View {
        switch isOn {
        case true?: StatusLabel(true.title, symbol: "checkmark.circle", tone: .positive)
        case false?: StatusLabel(false.title, symbol: "circle.slash", tone: .neutral)
        case nil: StatusLabel(SetupKey.unknown, symbol: "questionmark.circle", tone: .attention)
        }
    }
}

struct PolicyNoticeView: View {
    let notice: PolicyNotice

    var body: some View {
        Notice {
            Text(plain: notice.title)
                .font(.headline)
            let sentences = notice.sentences
            ForEach(sentences.indices, id: \.self) { Text(plain: sentences[$0]) }
            if let quote = notice.quote { Text(verbatim: quote) }
        }
    }
}
