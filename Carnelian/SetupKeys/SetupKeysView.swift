import NetBirdKit
import SwiftUI

struct SetupKeysView: View {
    let keys: SetupKeyStore
    let groups: GroupStore
    /// Not kept in the model: read-only mode can change while the list is open.
    let session: ServerSession
    @Binding var filter: SetupKeyFilter
    let selected: SetupKey.ID?
    /// On the iPhone the list already exists behind the menu, and stays behind an open key.
    let isCovered: Bool
    let open: (SetupKey.ID) -> Void
    @State private var new: NewSetupKeySheet
    @State private var position = ScrollPosition()

    static let notLoaded = LocalizedStringResource("Setup keys not loaded", comment: "Title of a notice. The reason follows. 'Setup key' is a NetBird term.")

    init(
        keys: SetupKeyStore, groups: GroupStore, session: ServerSession, filter: Binding<SetupKeyFilter>, selected: SetupKey.ID?, isCovered: Bool,
        open: @escaping (SetupKey.ID) -> Void
    ) {
        self.keys = keys
        self.groups = groups
        self.session = session
        _filter = filter
        self.selected = selected
        self.isCovered = isCovered
        self.open = open
        _new = State(initialValue: NewSetupKeySheet(keys: keys, groups: groups))
    }

    var body: some View {
        // The sheet hangs on something that stays when the list comes or goes.
        ZStack {
            if let list = keys.list {
                page(SetupKeyListModel(list: list, filter: filter))
            } else if let problem = keys.problem, !keys.isLoading {
                ErrorView(error: problem) { Task { await keys.load() } }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(Text(plain: Area.setupKeys.title))
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
        .toolbar {
            if SetupKeyRights(session).creates, keys.list != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await new.start(session) } } label: {
                        Label { Text(plain: ShownSecret.Kind.setupKeyTitle) } icon: { Image(systemName: "plus") }
                    }
                    .disabled(new.isPreparing)
                }
            }
        }
        .sheet(item: $new.form, onDismiss: new.sheetGone) { form in
            NewSetupKeyView(model: form, session: session) { finish($0) }
        }
        .showsReport(new.noticeCount, at: $position) { [NewSetupKeyModel.mayExist, NewSetupKeySheet.mayBeInTheList] }
        .showsReport(session.reads.unseenCount, at: $position) { new.unseen(session).last.map { [UnseenSecret.title] + $0.sentences(in: session) } ?? [] }
    }

    private func finish(_ id: SetupKey.ID) {
        new.form = nil
        // The search or the filter could hide it.
        filter = SetupKeyFilter()
        open(id)
    }

    private func page(_ model: SetupKeyListModel) -> some View {
        let visible = model.visible
        return Page {
            SearchField(LocalizedStringResource("Search by name", comment: "In the search field above a list."), text: $filter.text)
            StatusFilterBar(
                all: LocalizedStringResource("All", comment: "Filter that shows every entry of a list. Not the NetBird group of the same name."),
                statuses: SetupKeyFilter.Status.allCases, chosen: $filter.status, isCovered: isCovered, title: \.title, count: model.count
            ) { EmptyView() }
            if new.mayHaveBeenCreated { ReportNotice(title: NewSetupKeyModel.mayExist, sentences: [NewSetupKeySheet.mayBeInTheList]) }
            UnseenNotices(unseen: new.unseen(session), session: session)
            if let problem = keys.problem { NotLoaded(Self.notLoaded, problem: problem) }
            if let note = model.list.skippedNote {
                Notice { Text(plain: note) }
            }
            if visible.isEmpty {
                nothing(isFiltered: !model.list.items.isEmpty)
            } else {
                Card {
                    LazyVStack(spacing: 0) {
                        ForEach(visible) { key in
                            if key.id != visible.first?.id { RowSeparator() }
                            Button { open(key.id) } label: { SetupKeyRow(key: key, isSelected: key.id == selected) }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(key.id == selected ? .isSelected : [])
                        }
                    }
                }
            }
        }
        .scrollPosition($position)
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await keys.load() }
    }

    @ViewBuilder private func nothing(isFiltered: Bool) -> some View {
        if isFiltered {
            VStack(spacing: 8) {
                Text("No setup key matches", comment: "In place of the list of setup keys, when the search or the filter finds none.")
                    .font(.headline)
                PlainButton(LocalizedStringResource("Show all setup keys", comment: "Button that clears the search and the filter.")) { filter = SetupKeyFilter() }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 32)
        } else {
            Text("There are no setup keys in this network yet.", comment: "In place of the list of setup keys. 'Setup key' is a NetBird term.")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct SetupKeyRow: View {
    let key: SetupKey
    let isSelected: Bool

    var body: some View {
        RowLabel {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(name: key.displayName)
                        .fontWeight(.medium)
                        .foregroundStyle(isSelected ? Theme.accent : Theme.ink)
                    detail(key.typeText)
                    detail(LocalizedStringResource("Uses: \(String(localized: key.usesText))", comment: "On a setup key in the list. The placeholder is for example '3 of 10' or '3, no limit'."))
                    detail(key.expiryText())
                    SetupKeyStatusLabel(key: key)
                }
                // The lazy stack offers less height than large texts need, and they were cut off instead of wrapped.
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .accessibilityHidden(true)
            }
        }
        .background(isSelected ? Theme.soft : .clear)
        .accessibilityElement(children: .combine)
    }

    private func detail(_ text: LocalizedStringResource) -> some View {
        Text(plain: text)
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryInk)
    }
}

struct SetupKeyStatusLabel: View {
    let key: SetupKey

    var body: some View {
        switch key.status() {
        case .valid?: StatusLabel(SetupKeyFilter.Status.valid.title, symbol: "checkmark.circle", tone: .positive)
        case .expired?: StatusLabel(SetupKeyFilter.Status.expired.title, symbol: "clock.badge.xmark", tone: .attention)
        case .revoked?: StatusLabel(SetupKeyFilter.Status.revoked.title, symbol: "nosign", tone: .attention)
        case .usedUp?: StatusLabel(SetupKeyFilter.Status.usedUp.title, symbol: "circle.slash", tone: .neutral)
        // A state the app does not know is shown as it is.
        case nil: StatusLabel(key.state.flatMap { $0.isEmpty ? nil : .finished($0.withBreakPoints) } ?? SetupKey.unknown, symbol: "questionmark.circle", tone: .neutral)
        }
    }
}
