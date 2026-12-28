import NetBirdKit
import SwiftUI

struct PeersView: View {
    let peers: PeerStore
    @Binding var filter: PeerFilter
    let selected: Peer.ID?
    /// On the iPhone the list already exists behind the menu, and stays behind an open peer.
    var isCovered = false
    let open: (Peer.ID) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Like the list on an upright iPad. Every iPhone is wider.
    @State private var isNarrow = false

    var body: some View {
        Group {
            if let list = peers.list {
                page(PeerListModel(list: list, filter: filter))
            } else if let problem = peers.problem, !peers.isLoading {
                ErrorView(error: problem) { Task { await peers.load() } }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: Bool.self) { $0.size.width < 360 } action: { isNarrow = $0 }
        .navigationTitle(Text(plain: Area.peers.title))
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
    }

    private func page(_ model: PeerListModel) -> some View {
        let visible = model.visible
        return Page {
            // The long one would shrink to fit, or end in "...".
            SearchField(
                typeSize.isAccessibilitySize || isNarrow
                    ? LocalizedStringResource("Search", comment: "In the search field above a list, when there is little room.")
                    : LocalizedStringResource("Search name, address or DNS", comment: "In the search field above the list of peers."),
                text: $filter.text
            )
            PeerFilterBar(model: model, filter: $filter, isCovered: isCovered)
            if let problem = peers.problem { PeersNotLoaded(problem: problem) }
            if let note = model.skippedNote {
                Notice { Text(plain: note) }
            }
            if visible.isEmpty {
                nothing(isFiltered: !filter.isEmpty)
            } else {
                Card {
                    // Lazy, a network can have thousands of peers.
                    LazyVStack(spacing: 0) {
                        ForEach(visible) { peer in
                            if peer.id != visible.first?.id { RowSeparator() }
                            Button { open(peer.id) } label: { PeerRow(peer: peer, isSelected: peer.id == selected) }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(peer.id == selected ? .isSelected : [])
                        }
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await peers.load() }
    }

    @ViewBuilder private func nothing(isFiltered: Bool) -> some View {
        if isFiltered {
            VStack(spacing: 8) {
                Text("No peer matches", comment: "In place of the list of peers, when the search or the filter finds none.")
                    .font(.headline)
                PlainButton(LocalizedStringResource("Show all peers", comment: "Button that clears the search and the filter.")) { filter = PeerFilter() }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 32)
        } else {
            Text("There are no peers in this network yet.", comment: "In place of the list of peers. 'Peer' is a NetBird term.")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The latest load failed, and what is on screen may be old.
struct PeersNotLoaded: View {
    let problem: APIError

    var body: some View {
        let text = ErrorText(problem)
        Notice {
            Text("Peers not loaded", comment: "Title of a notice in the menu. The reason follows. 'Peers' is a NetBird term.")
                .font(.headline)
            Text(plain: text.advice)
            if let quote = text.quote { Text(verbatim: quote) }
        }
    }
}

private struct PeerRow: View {
    let peer: Peer
    let isSelected: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        RowLabel {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    // Side by side, a large text would leave no room for the other one.
                    let layout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                    layout {
                        Text(name: peer.displayName)
                            .fontWeight(.medium)
                            .foregroundStyle(isSelected ? Theme.accent : Theme.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        PeerStatusLabel(peer: peer, isShort: true)
                    }
                    let place = [peer.ip, peer.os].compactMap(\.self).filter { !$0.isEmpty }
                    if !place.isEmpty { detail(place.joined(separator: " · ")) }
                    // Every peer is in All.
                    let groups = (peer.groups ?? []).filter { $0.name != "All" }.map(\.displayName)
                    if !groups.isEmpty { detail(groups.joined(separator: ", ")) }
                }
                // The lazy stack offers less height than large texts need, and they were cut off instead of wrapped.
                .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.secondaryInk)
                    .accessibilityHidden(true)
            }
        }
        .background(isSelected ? Theme.soft : .clear)
        .accessibilityElement(children: .combine)
    }

    private func detail(_ text: String) -> some View {
        Text(name: text)
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryInk)
            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
    }
}

struct PeerStatusLabel: View {
    let peer: Peer
    /// For the list, where the symbol stands for "offline". VoiceOver still says it.
    var isShort = false

    var body: some View {
        if peer.needsLogin {
            StatusLabel(LocalizedStringResource("Login expired", comment: "State of a peer that has to sign in to the network again."), symbol: "exclamationmark.triangle.fill", tone: .attention)
        } else {
            switch peer.isConnected {
            case true?: StatusLabel(PeerFilter.Status.online.title, symbol: "circle.fill", tone: .positive)
            case false?: offline
            case nil: StatusLabel(LocalizedStringResource("Unknown", comment: "State of a peer when the server does not say whether it is online."), symbol: "questionmark.circle", tone: .neutral)
            }
        }
    }

    @ViewBuilder private var offline: some View {
        if let lastSeen = peer.lastSeen {
            let time = lastSeen.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
            let long = LocalizedStringResource("Offline, last seen \(time)", comment: "State of a peer. The placeholder is a time such as '2 hr. ago'.")
            if isShort {
                StatusLabel(.finished(time), symbol: "circle", tone: .neutral)
                    .accessibilityLabel(Text(plain: long))
            } else {
                StatusLabel(long, symbol: "circle", tone: .neutral)
            }
        } else {
            StatusLabel(PeerFilter.Status.offline.title, symbol: "circle", tone: .neutral)
        }
    }
}

extension PeerFilter.Status {
    var title: LocalizedStringResource {
        switch self {
        case .online: LocalizedStringResource("Online", comment: "State of a peer, and the filter for it.")
        case .offline: LocalizedStringResource("Offline", comment: "State of a peer, and the filter for it.")
        case .loginExpired: LocalizedStringResource("Login expired", comment: "State of a peer that has to sign in to the network again.")
        }
    }
}

/// Which peers the list shows, with their numbers.
struct PeerFilterBar: View {
    let model: PeerListModel
    @Binding var filter: PeerFilter
    var isCovered = false
    @State private var position = ScrollPosition()

    private static func position(of status: PeerFilter.Status?) -> ScrollPosition {
        // "All" is the start of the bar.
        guard let status else { return ScrollPosition(edge: .leading) }
        return ScrollPosition(id: status, anchor: .leading)
    }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip(LocalizedStringResource("All", comment: "Filter that shows every peer. Not the NetBird group of the same name."), nil)
                ForEach(PeerFilter.Status.allCases, id: \.self) { status in chip(status.title, status).id(status) }
                groups
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .scrollPosition($position)
        // The menu can choose a filter that would be off the screen at the start of the bar. SwiftUI loses the scroll
        // while the list is covered, and still in the moment it comes back.
        .task(id: isCovered) {
            try? await Task.sleep(for: .milliseconds(1))
            if !isCovered, !Task.isCancelled { position = Self.position(of: filter.status) }
        }
        .onChange(of: filter.status) {
            if !isCovered { withAnimation { position = Self.position(of: filter.status) } }
        }
    }

    private func chip(_ title: LocalizedStringResource, _ status: PeerFilter.Status?) -> some View {
        Button { filter.status = status } label: {
            FilterChip(isOn: filter.status == status) {
                Text(plain: title)
                Text(verbatim: model.count(status).formatted())
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(filter.status == status ? .isSelected : [])
    }

    @ViewBuilder private var groups: some View {
        let groups = model.groups
        if !groups.isEmpty {
            let chosen = groups.first { $0.id == filter.groupID }
            Menu {
                Picker(selection: $filter.groupID) {
                    Text("Every group", comment: "Choice in the filter that shows the peers of all groups.").tag(String?.none)
                    ForEach(groups) { Text(name: $0.displayName).tag(String?.some($0.id)) }
                } label: {
                    Text("Group", comment: "Filter for the peers of one NetBird group.")
                }
            } label: {
                FilterChip(isOn: filter.groupID != nil) {
                    if let chosen {
                        Text(name: chosen.displayName)
                    } else {
                        Text("Group", comment: "Filter for the peers of one NetBird group.")
                    }
                    Image(systemName: "chevron.down")
                        .font(.footnote.bold())
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel(Text("Group", comment: "Filter for the peers of one NetBird group."))
            .accessibilityValue(chosen.map { Text(name: $0.displayName) } ?? Text("Every group", comment: "Choice in the filter that shows the peers of all groups."))
        }
    }
}

private struct FilterChip<Content: View>: View {
    let isOn: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 6) {
            // Not by colour alone.
            if isOn {
                Image(systemName: "checkmark")
                    .font(.footnote.bold())
                    .accessibilityHidden(true)
            }
            content
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(isOn ? Theme.onAccent : Theme.ink)
        .padding(.horizontal, 14)
        .frame(minWidth: 44, minHeight: 44)
        .background(isOn ? Theme.accent : Theme.card, in: .capsule)
        .contentShape(.capsule)
        .accessibilityElement(children: .combine)
    }
}

private struct SearchField: View {
    let prompt: LocalizedStringResource
    @Binding var text: String

    init(_ prompt: LocalizedStringResource, text: Binding<String>) {
        self.prompt = prompt
        _text = text
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.secondaryInk)
                .accessibilityHidden(true)
            // With a prompt of its own a field tells VoiceOver only that, so the prompt says what the field is for.
            TextField(text: $text, prompt: Text(plain: prompt).foregroundStyle(Theme.secondaryInk)) { Text(plain: prompt) }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .frame(minHeight: 48)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.secondaryInk)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Clear the search", comment: "VoiceOver label of the button that empties a search field."))
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, text.isEmpty ? 14 : 2)
        .background(Theme.card, in: .rect(cornerRadius: Theme.cardRadius))
        .overlay { RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.separator) }
    }
}
