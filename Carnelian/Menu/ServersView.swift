import NetBirdKit
import SwiftUI

/// The sheet behind the server's name.
struct ServersView: View {
    let servers: [ServerRecord]
    let current: ServerRecord?
    let choose: (ServerRecord) -> Void
    let add: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Page {
                Heading(LocalizedStringResource("Choose a server", comment: "Title above the list of saved servers."))
                Card {
                    ForEach(servers) { server in
                        if server != servers.first { RowSeparator() }
                        ChoiceRow(isChosen: server == current) { choose(server) } content: { ServerLabel(server: server) }
                    }
                }
                PlainButton(LocalizedStringResource("Add a server", comment: "Title of the first step, and the button that leads to it."), action: add)
            }
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar { DoneButton(action: dismiss.callAsFunction) }
        }
        .tint(Theme.accent)
    }
}

/// While none of several servers was chosen yet.
struct ServerChoiceView: View {
    let servers: [ServerRecord]
    let choose: (ServerRecord) -> Void
    let add: () -> Void

    var body: some View {
        Page {
            Heading(LocalizedStringResource("Choose a server", comment: "Title above the list of saved servers."))
            Card {
                ForEach(servers) { server in
                    if server != servers.first { RowSeparator() }
                    Button { choose(server) } label: {
                        RowLabel {
                            VStack(alignment: .leading, spacing: 4) { ServerLabel(server: server) }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            PlainButton(LocalizedStringResource("Add a server", comment: "Title of the first step, and the button that leads to it."), action: add)
        }
    }
}

private struct ServerLabel: View {
    let server: ServerRecord

    var body: some View {
        Text(name: server.name)
            .font(.body.weight(.medium))
        Text(name: server.address.origin)
            .font(.subheadline)
            .foregroundStyle(Theme.secondaryInk)
    }
}

struct DoneButton: ToolbarContent {
    let action: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button(action: action) {
                Text("Done", comment: "Button that closes a page.")
            }
        }
    }
}
