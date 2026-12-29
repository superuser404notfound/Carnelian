import NetBirdKit
import SwiftUI

struct GroupsView: View {
    let groups: GroupStore
    /// Not kept in the model: read-only mode can change while the list is open.
    let session: ServerSession
    let selected: NetBirdGroup.ID?
    let open: (NetBirdGroup.ID) -> Void
    @State private var new: NewGroupModel
    @State private var text = ""
    @State private var position = ScrollPosition()

    static let notLoaded = LocalizedStringResource("Groups not loaded", comment: "Title of a notice. The reason follows. 'Groups' is a NetBird term.")
    private static let newTitle = LocalizedStringResource("New group", comment: "Title of the form for a new group, and the button that opens it. 'Group' is a NetBird term.")

    init(groups: GroupStore, peers: PeerStore, session: ServerSession, selected: NetBirdGroup.ID?, open: @escaping (NetBirdGroup.ID) -> Void) {
        self.groups = groups
        self.session = session
        self.selected = selected
        self.open = open
        _new = State(initialValue: NewGroupModel(groups: groups, peers: peers, session: session))
    }

    var body: some View {
        // The sheet hangs on something that stays when the list comes or goes.
        ZStack {
            if let list = groups.list {
                page(list)
            } else if let problem = groups.problem, !groups.isLoading {
                ErrorView(error: problem) { Task { await groups.load() } }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(Text(plain: Area.groups.title))
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
        .toolbar {
            if GroupRights(session).creates, groups.list != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await new.start() } } label: {
                        Label { Text(plain: Self.newTitle) } icon: { Image(systemName: "plus") }
                    }
                    .disabled(new.isPreparing)
                }
            }
        }
        .sheet(item: $new.form) { form in
            GroupEditView(model: form) {
                guard let id = new.finish() else { return }
                // The search could hide it.
                text = ""
                open(id)
            }
        }
        .onChange(of: new.noticeCount) {
            guard let report = new.report else { return }
            withAnimation { position.scrollTo(edge: .top) }
            AccessibilityNotification.Announcement(([report.title] + report.sentences).map { String(localized: $0) }.joined(separator: " ")).post()
        }
    }

    private func page(_ list: ModelList<NetBirdGroup>) -> some View {
        let visible = GroupListModel(list: list, text: text).visible
        return Page {
            SearchField(LocalizedStringResource("Search by name", comment: "In the search field above a list."), text: $text)
            if let report = new.report {
                Notice {
                    Text(plain: report.title)
                        .font(.headline)
                    ForEach(report.sentences.indices, id: \.self) { Text(plain: report.sentences[$0]) }
                }
            }
            if let problem = groups.problem { NotLoaded(Self.notLoaded, problem: problem) }
            if let note = list.skippedNote {
                Notice { Text(plain: note) }
            }
            if visible.isEmpty {
                nothing(isFiltered: !list.items.isEmpty)
            } else {
                Card {
                    LazyVStack(spacing: 0) {
                        ForEach(visible) { group in
                            if group.id != visible.first?.id { RowSeparator() }
                            Button { open(group.id) } label: { GroupRow(group: group, isSelected: group.id == selected) }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(group.id == selected ? .isSelected : [])
                        }
                    }
                }
            }
        }
        .scrollPosition($position)
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await groups.load() }
    }

    @ViewBuilder private func nothing(isFiltered: Bool) -> some View {
        if isFiltered {
            VStack(spacing: 8) {
                Text("No group matches", comment: "In place of the list of groups, when the search finds none.")
                    .font(.headline)
                PlainButton(LocalizedStringResource("Show all groups", comment: "Button that clears the search.")) { text = "" }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 32)
        } else {
            Text("There are no groups in this network yet.", comment: "In place of the list of groups. 'Group' is a NetBird term.")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct GroupRow: View {
    let group: NetBirdGroup
    let isSelected: Bool

    var body: some View {
        RowLabel {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(name: group.displayName)
                        .fontWeight(.medium)
                        .foregroundStyle(isSelected ? Theme.accent : Theme.ink)
                    GroupCounts(group: group)
                    GroupOriginLabel(group: group)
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
}

/// How many peers and resources are in a group. A number the server did not send is missing.
struct GroupCounts: View {
    let group: NetBirdGroup

    var body: some View {
        let counts = [
            group.peerCount.map { LocalizedStringResource("\($0) peers", comment: "The number of peers in a group. 'Peer' is a NetBird term.") },
            group.resourceCount.map { LocalizedStringResource("\($0) resources", comment: "The number of network resources in a group. 'Resource' is a NetBird term.") },
        ].compactMap(\.self)
        if !counts.isEmpty {
            Text(verbatim: counts.map { String(localized: $0) }.joined(separator: " · "))
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
        }
    }
}

/// Where a group comes from, if not from somebody who made it.
struct GroupOriginLabel: View {
    let group: NetBirdGroup

    var body: some View {
        switch group.origin {
        case .login?: StatusLabel(LocalizedStringResource("From the login", comment: "Mark of a group that the login service gives to its users."), symbol: "person.badge.key", tone: .neutral)
        case .integration?: StatusLabel(LocalizedStringResource("From an integration", comment: "Mark of a group that a connected directory service manages."), symbol: "arrow.triangle.2.circlepath", tone: .neutral)
        case nil: EmptyView()
        }
    }
}
