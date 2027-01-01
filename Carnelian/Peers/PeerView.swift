import NetBirdKit
import SwiftUI

struct PeerView: View {
    let peers: PeerStore
    /// Not kept in the model: read-only mode can change while the page is open.
    let session: ServerSession
    /// The list next to this page shows it already.
    let isAlone: Bool
    /// The peer was deleted here.
    let close: () -> Void
    @State private var model: PeerDetailModel
    @State private var warning: ChangeWarning?
    @State private var position = ScrollPosition()

    init(id: Peer.ID, peers: PeerStore, session: ServerSession, isAlone: Bool, close: @escaping () -> Void) {
        self.peers = peers
        self.session = session
        self.isAlone = isAlone
        self.close = close
        _model = State(initialValue: PeerDetailModel(id: id, peers: peers, session: session))
    }

    static let isHidden = LocalizedStringResource("Someone deleted this peer, or your NetBird user is not allowed to see it any more.", comment: "Sentence in place of the page of a peer, below 'This peer is gone'. Both are possible, the app does not know which.")

    var body: some View {
        // The sheets hang on something that stays when the peer goes.
        ZStack {
            if let peer = model.peer {
                page(peer, PeerRights(session))
            } else if peers.list == nil {
                ProgressView()
            } else if !model.isDeleted {
                MessageView(
                    symbol: "questionmark.circle",
                    title: LocalizedStringResource("This peer is gone", comment: "In place of a peer's page. It is not in the network any more."),
                    text: Self.isHidden
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationBarTitleDisplayMode(.inline)
        .solidTopBar()
        .confirmChange(item: $warning)
        .sheet(item: $model.editing) { form in
            PeerEditView(model: form, rights: PeerRights(session)) { model.finishEditing() }
        }
        // Not before the question is off the screen, it would be left without its page.
        .onChange(of: model.isDeleted && warning == nil) { if model.isDeleted, warning == nil { close() } }
        .showsReport(model.noticeCount, at: $position) {
            guard let report = model.report, !report.isEmpty else { return [] }
            return [report.title] + report.sentences
        }
        .onChange(of: model.noticeCount) {
            if let text = model.deleteProblem.map(ErrorText.init) { announce([Self.notDeleted, text.advice]) }
        }
        .task { await model.loadUserName() }
    }

    private static let notDeleted = LocalizedStringResource("The peer was not deleted", comment: "Error title. The reason follows.")

    private func page(_ peer: Peer, _ rights: PeerRights) -> some View {
        Page(spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text(name: peer.displayName)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                PeerStatusLabel(peer: peer)
            }
            notices
            if rights.changesPeers, !peer.isEditable {
                Notice {
                    Text("The server did not send everything about this peer, so Carnelian cannot change it safely. Use the NetBird dashboard.", comment: "Notice on the page of a peer that can only be shown.")
                }
            }
            connection(peer)
            client(peer)
            settings(peer)
            groups(peer)
            reachable
            // Here and not at the top, which can be off the screen when the button was tapped.
            if let problem = model.deleteProblem {
                Notice {
                    let text = ErrorText(problem)
                    Text(plain: Self.notDeleted)
                        .font(.headline)
                    Text(plain: text.advice)
                    if let quote = text.quote { Text(verbatim: quote) }
                }
            }
            if rights.deletes { delete }
        }
        .scrollPosition($position)
        .refreshable { await model.refresh() }
        .toolbar {
            if rights.changesPeers && peer.isEditable || rights.changesGroups {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await model.edit() } } label: {
                        Text("Edit", comment: "Button that opens the form for a peer, a user, a group, a policy or a setup key.")
                    }
                    .disabled(model.isPreparing)
                }
            }
        }
    }

    @ViewBuilder private var notices: some View {
        if let report = model.report, !report.isEmpty {
            ReportNotice(title: report.title, sentences: report.sentences)
        }
        if isAlone, let problem = peers.problem { NotLoaded(PeersView.notLoaded, problem: problem) }
    }

    // MARK: Values

    /// A row is missing if the server did not send its value.
    private struct Row: Identifiable {
        let title: LocalizedStringResource
        let value: Text
        var id: String { title.key }

        init?(_ title: LocalizedStringResource, _ value: String?) {
            guard let value, !value.isEmpty else { return nil }
            self.title = title
            self.value = Text(name: value)
        }

        init?(_ title: LocalizedStringResource, _ date: Date?) {
            guard let date else { return nil }
            self.title = title
            value = Text(verbatim: date.formatted(date: .abbreviated, time: .shortened))
        }

        init?(_ title: LocalizedStringResource, _ isOn: Bool?) {
            guard let isOn else { return nil }
            self.title = title
            value = Text(plain: isOn.title)
        }
    }

    @ViewBuilder private func section(_ title: LocalizedStringResource, _ rows: [Row?]) -> some View {
        let rows = rows.compactMap(\.self)
        if !rows.isEmpty {
            SettingsSection(title: title) {
                Card {
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { RowSeparator() }
                        ValueRow(title: row.title, value: row.value)
                    }
                }
            }
        }
    }

    private func connection(_ peer: Peer) -> some View {
        let place = [peer.cityName, peer.countryCode].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", ")
        return section(LocalizedStringResource("Connection", comment: "Heading on the page of a peer."), [
            Row(LocalizedStringResource("Address", comment: "Label of a peer's address in the NetBird network."), peer.ip),
            Row(LocalizedStringResource("IPv6 address", comment: "Label of a peer's address in the NetBird network."), peer.ipv6),
            Row(LocalizedStringResource("DNS name", comment: "Label of a peer's name in the NetBird DNS."), peer.dnsLabel),
            Row(LocalizedStringResource("Extra DNS labels", comment: "Additional DNS names of a peer, and the setting of a setup key that allows them, as in the NetBird dashboard. Example: a peer named 'nas' can also be found as 'files'."), peer.extraDNSLabels?.joined(separator: ", ")),
            Row(LocalizedStringResource("Connects from", comment: "Label of the public address a peer connects from."), peer.connectionIP),
            Row(LocalizedStringResource("Location", comment: "Label of the city and country a peer connects from."), place),
            Row(LocalizedStringResource("Last seen", comment: "Label of the time a peer was last online."), peer.lastSeen),
        ])
    }

    private func client(_ peer: Peer) -> some View {
        section(LocalizedStringResource("Device", comment: "Heading on the page of a peer."), [
            Row(LocalizedStringResource("System", comment: "Label of a peer's operating system."), peer.os),
            Row(LocalizedStringResource("Kernel", comment: "Label of the version of a peer's operating system kernel."), peer.kernelVersion),
            Row(LocalizedStringResource("NetBird version", comment: "Label of the version of the NetBird client on a peer."), peer.version),
            Row(LocalizedStringResource("NetBird app version", comment: "Label of the version of the NetBird app with a user interface on a peer."), peer.uiVersion),
            Row(LocalizedStringResource("Serial number", comment: "Label of the serial number of a device."), peer.serialNumber),
            Row(LocalizedStringResource("User", comment: "Label of the NetBird user a peer belongs to."), model.userName ?? peer.userID),
            Row(LocalizedStringResource("Last login", comment: "Label of the time a peer or a user last signed in. The act of signing in is meant."), peer.lastLogin),
        ])
    }

    private func settings(_ peer: Peer) -> some View {
        section(LocalizedStringResource("Settings", comment: "Heading above the settings of a peer, such as 'SSH access'."), [
            Row(PeerEditModel.Field.ssh.title, peer.isSSHEnabled),
            Row(PeerEditModel.Field.loginExpiration.title, peer.isLoginExpirationEnabled),
            Row(PeerEditModel.Field.inactivityExpiration.title, peer.isInactivityExpirationEnabled),
        ])
    }

    @ViewBuilder private func groups(_ peer: Peer) -> some View {
        if let groups = peer.groups, !groups.isEmpty {
            SettingsSection(title: Area.groups.titleInPage) {
                Card {
                    LazyVStack(spacing: 0) {
                        ForEach(groups) { group in
                            if group.id != groups.first?.id { RowSeparator() }
                            RowLabel { Text(name: group.displayName) }
                        }
                    }
                }
            }
        }
    }

    // MARK: Reachable peers

    private var reachable: some View {
        SettingsSection(title: LocalizedStringResource("Can reach", comment: "Heading above the peers that a peer may connect to.")) {
            Card {
                let rows = model.reachableRows
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 { RowSeparator() }
                    switch rows[index] {
                    case .ask:
                        ActionRow(LocalizedStringResource("Show the peers", comment: "Button that loads the peers that a peer may connect to.")) { Task { await model.loadReachable() } }
                    case .loading:
                        RowLabel {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        }
                    case .problem(let problem):
                        let text = ErrorText(problem)
                        RowLabel {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(plain: text.title).fontWeight(.medium)
                                Text(plain: text.advice)
                            }
                        }
                        RowSeparator()
                        ActionRow(text.retryTitle) { Task { await model.loadReachable() } }
                    case .peers:
                        if let list = model.reachable { reachableRows(list) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func reachableRows(_ list: ModelList<Peer>) -> some View {
        if let note = list.skippedNote {
            RowLabel { Text(plain: note) }
        }
        if list.items.isEmpty, list.skipped == 0 {
            RowLabel { Text("No other peer", comment: "In place of a list. A peer may not connect to any other peer.") }
        }
        let items = PeerListModel(list: list).visible
        LazyVStack(spacing: 0) {
            ForEach(items) { peer in
                if peer.id != items.first?.id { RowSeparator() }
                ValueRow(title: nil, value: Text(name: peer.ip ?? ""), name: peer.displayName)
            }
        }
    }

    // MARK: Deleting

    private var delete: some View {
        Button {
            Task { warning = await model.deleteWarning() }
        } label: {
            RowLabel {
                HStack(spacing: 10) {
                    if model.isPreparing { ProgressView() }
                    Text("Delete peer", comment: "Button that removes a peer from the network. 'Peer' is a NetBird term.")
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(model.isPreparing)
        .background(Theme.card, in: .rect(cornerRadius: Theme.cardRadius))
    }
}

extension Bool {
    var title: LocalizedStringResource {
        self
            ? LocalizedStringResource("On", comment: "Value of a setting of a peer or a setup key such as 'SSH access', or the state of a policy or of one of its rules. Also the filter for such policies.")
            : LocalizedStringResource("Off", comment: "Value of a setting of a peer or a setup key such as 'SSH access', or the state of a policy or of one of its rules. Also the filter for such policies.")
    }
}

/// A label and its value, side by side while both fit.
struct ValueRow: View {
    let title: LocalizedStringResource?
    let value: Text
    /// In place of the title, for something that has a name from the server.
    var name: String?

    var body: some View {
        RowLabel {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    label.lineLimit(1).fixedSize()
                    Spacer(minLength: 0)
                    value.foregroundStyle(Theme.secondaryInk).lineLimit(1).fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    label
                    value.foregroundStyle(Theme.secondaryInk)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var label: Text { title.map { Text(plain: $0) } ?? Text(name: name ?? "") }
}
