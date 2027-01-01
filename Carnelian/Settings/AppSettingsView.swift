import NetBirdKit
import SwiftUI

/// The app's own settings. They change nothing on a server.
struct AppSettingsView: View {
    let model: AppModel
    let tools: ConnectTools
    /// Leaves the settings for the way to a server.
    let connect: (ServerRecord?) -> Void
    /// The pages on top of the first one.
    @State private var path: [ServerRecord]
    @State private var isSyncRefused = false
    @State private var isDelayRefused = false
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, tools: ConnectTools, server: ServerRecord?, connect: @escaping (ServerRecord?) -> Void) {
        self.model = model
        self.tools = tools
        self.connect = connect
        _path = State(initialValue: server.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            Page(spacing: 24) {
                lock
                sync
                servers
            }
            .background(Theme.background)
            .navigationTitle(Text("App settings", comment: "Title of the app's own settings, and the button that opens them. Not NetBird's settings."))
            .navigationBarTitleDisplayMode(.inline)
            .solidTopBar()
            .toolbar { DoneButton(action: dismiss.callAsFunction) }
            .navigationDestination(for: ServerRecord.self) { server in
                ServerSettingsView(model: ServerSettingsModel(app: model, tools: tools, server: server), connect: connect)
                    .toolbar { DoneButton(action: dismiss.callAsFunction) }
            }
        }
        .tint(Theme.accent)
    }

    private var lock: some View {
        SettingsSection(
            title: LocalizedStringResource("Lock the app", comment: "Heading above the choices for how long the app may be in the background before it locks. 'Locked' is meant like the passcode lock of an iPhone. It has nothing to do with blocking a user."),
            note: LocalizedStringResource("The time is measured from the moment you leave the app. While the app is locked, your logins are not in memory.", comment: "Note below the choices for the lock, such as 'After 1 minute'. Locking is meant like the passcode lock of an iPhone.")
        ) {
            Card {
                ForEach(LockDelay.allCases, id: \.self) { delay in
                    if delay != LockDelay.allCases.first { RowSeparator() }
                    ChoiceRow(isChosen: model.lockDelay == delay) { setLockDelay(delay) } content: { Text(plain: delay.title) }
                }
            }
            if isDelayRefused { SyncRepair.refusal }
        }
    }

    @ViewBuilder private var sync: some View {
        let title = LocalizedStringResource("Server list in iCloud", comment: "Heading above the switch that syncs the list of servers.")
        if model.servers.isSyncSwitchDamaged {
            SettingsSection(title: title) {
                Notice {
                    Text(plain: SyncRepair.title)
                        .font(.headline)
                    Text(plain: SyncRepair.text)
                }
                SyncRepair(model: model)
            }
        } else {
            SettingsSection(
                title: title,
                note: LocalizedStringResource("Your other devices get the name and the address of each server through iCloud Keychain. Logins never leave this device.", comment: "Note below the switch that syncs the list of servers.")
            ) {
                Card {
                    Toggle(isOn: Binding { model.servers.isSyncOn } set: { setSync($0) }) {
                        Text("Sync the server list", comment: "Switch in the app settings.")
                    }
                    .padding(14)
                }
                if isSyncRefused { SyncRepair.refusal }
            }
        }
    }

    private func setLockDelay(_ delay: LockDelay) {
        do {
            try model.setLockDelay(delay)
            isDelayRefused = false
        } catch {
            isDelayRefused = true
        }
    }

    private func setSync(_ isOn: Bool) {
        do {
            try model.setSync(isOn)
            isSyncRefused = false
        } catch {
            isSyncRefused = true
        }
    }

    private var servers: some View {
        SettingsSection(title: LocalizedStringResource("Servers", comment: "Heading above the list of saved servers in the app settings.")) {
            Card {
                ForEach(model.servers.servers) { server in
                    NavigationLink(value: server) {
                        NavigationRow(title: Text(name: server.name), subtitle: Text(name: server.address.origin))
                    }
                    .buttonStyle(.plain)
                    RowSeparator()
                }
                ActionRow(LocalizedStringResource("Add a server", comment: "Title of the first step, and the button that leads to it.")) { connect(nil) }
            }
        }
    }
}

private extension LockDelay {
    var title: LocalizedStringResource {
        switch self {
        case .atOnce: LocalizedStringResource("At once", comment: "Choice for when the app locks in the background.")
        case .oneMinute: LocalizedStringResource("After 1 minute", comment: "Choice for when the app locks in the background.")
        case .fiveMinutes: LocalizedStringResource("After 5 minutes", comment: "Choice for when the app locks in the background.")
        }
    }
}

/// The choice that writes a damaged sync switch anew.
struct SyncRepair: View {
    static let title = LocalizedStringResource("Choose again whether to sync", comment: "Title when the app cannot read whether the list of servers syncs through iCloud.")
    static let text = LocalizedStringResource("Carnelian cannot read whether your server list syncs through iCloud. Servers that are only in iCloud are missing until you turn it on. Nothing was deleted.", comment: "Text when the app cannot read whether the list of servers syncs through iCloud.")

    let model: AppModel
    @State private var isRefused = false

    var body: some View {
        VStack(spacing: 8) {
            Button { choose(true) } label: {
                Text("Turn iCloud sync on", comment: "Button that syncs the list of servers through iCloud.")
            }
            .buttonStyle(FilledButtonStyle())
            PlainButton(LocalizedStringResource("Keep it off", comment: "Button that leaves the list of servers on this device only.")) { choose(false) }
            if isRefused { Self.refusal }
        }
    }

    static var refusal: some View {
        Notice {
            Text("This device did not save your choice. Try again.", comment: "Notice when the keychain did not store a switch.")
        }
    }

    private func choose(_ isOn: Bool) {
        do {
            try model.setSync(isOn)
        } catch {
            isRefused = true
        }
    }
}
