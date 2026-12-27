import Foundation
import NetBirdKit
import Observation
import Security

nonisolated enum ServerListError: Error, Equatable {
    case keychain(OSStatus)
    case login(CredentialError)
    /// The certificate confirmed for a removed server is still stored. Everything else is done.
    case pin(CertificatePinError)
}

/// The saved servers. Name and address sync through iCloud Keychain, logins never do.
///
/// Deleting a synced item deletes it on every device of the user, and a synced item can also vanish because
/// the user signed out of iCloud or deleted its data. So a missing item never counts as a removed server:
/// - Removing everywhere first writes a synced mark with nothing but the ID, then deletes the item. Only a mark
///   makes the other devices drop the server and its login. It counts for good, whatever comes back later.
/// - A server that is gone without a mark stays on this device as a local item, together with its login.
///
/// Everything else works with local items and a local list of hidden servers:
/// - Sync off: each visible server gets a local copy and the synced items stay. Only local ones are shown, and
///   marks are ignored.
/// - Sync on again: marks count, missing servers are added, then the local copies go. A server that was changed
///   here in the meantime replaces the synced one, otherwise the synced one wins.
///
/// iOS does not tell when a synced item arrives. Call `reload()` on launch and on every return to the app.
@Observable final class ServerListStore {
    private(set) var servers: [ServerRecord] = []
    private var syncOn = true

    @ObservationIgnored private let credentials: any CredentialStoring
    @ObservationIgnored private let keychain: any KeychainAccess
    @ObservationIgnored private let pins: CertificatePins
    @ObservationIgnored private let defaults: UserDefaults

    init(
        credentials: any CredentialStoring = CredentialStore(),
        keychain: any KeychainAccess = SystemKeychain(),
        defaults: UserDefaults = .standard
    ) {
        self.credentials = credentials
        self.keychain = keychain
        pins = CertificatePins(keychain: keychain)
        self.defaults = defaults
        syncOn = Self.storedSync(defaults)
    }

    /// Keeps its old value if the keychain refuses, so a switch bound to it jumps back.
    var isSyncOn: Bool {
        get { syncOn }
        set {
            guard newValue != syncOn else { return }
            do throws(ServerListError) {
                if newValue { try shareLocalServers() } else { try copySyncedServers() }
                defaults.set(newValue, forKey: Self.syncKey)
                syncOn = newValue
                try reload()
            } catch {
                log("sync switch incomplete", error)
            }
        }
    }

    /// Throws if the keychain cannot be read, and leaves the list as it was. An empty list means no servers.
    func reload() throws(ServerListError) {
        for problem in try refresh() { log("server list incomplete", problem) }
    }

    /// The same address again shows a hidden server again, and changes the name of one that is already there.
    /// Returns the server as it is in the list, which may have another ID.
    @discardableResult
    func add(_ server: ServerRecord) throws(ServerListError) -> ServerRecord {
        let stored = try readAll()
        // A removed server that is still around is left to its mark.
        let twins = stored.items.filter { $0.record?.address == server.address && !stored.marks.contains($0.id) }
        let own = twins.filter(isOwn)
        if own.isEmpty {
            // Under its old ID, a mark would remove it again.
            let isMarked = stored.marks.contains(server.id)
            try insert(isMarked ? ServerRecord(id: UUID(), name: server.name, address: server.address) : server, synced: syncOn)
        } else {
            for item in own { try write(server.name, server.address, to: item) }
        }
        // Synced twins as well while sync is off, or the server would vanish when it is turned on.
        hidden = hidden.subtracting(twins.map(\.id) + [server.id])
        try reload()
        return servers.first { $0.address == server.address } ?? server
    }

    /// A login stays with the address it was made for, a new address starts signed out.
    func update(_ server: ServerRecord) throws(ServerListError) {
        let own = try readAll().items.filter(isOwn)
        let current = own.first { $0.id == server.id }?.record
        // Twins move along, otherwise the one left behind would show up as a second server.
        let affected = own.filter { $0.id == server.id || ($0.record != nil && $0.record?.address == current?.address) }
        guard !affected.isEmpty else { throw .keychain(errSecItemNotFound) }
        for item in affected { try write(server.name, server.address, to: item) }
        try reload()
    }

    /// Deletes the login and the confirmed certificate on this device in both cases.
    ///
    /// `everywhere: false` only hides the server here. `everywhere: true` needs sync to be on. With sync off it
    /// removes the server here and tells nobody, so it may come back from another device once sync is on again.
    ///
    /// After an error with `everywhere: true` the removal may already be decided. The next reload finishes it.
    func remove(_ server: ServerRecord, everywhere: Bool) throws(ServerListError) {
        let stored = try readAll()
        let addresses = Set(stored.items.filter { $0.id == server.id }.compactMap { $0.record?.address } + [server.address])
        // Twins too, or one of them would take the place of the removed server.
        let ids = Set(stored.items.filter { $0.record.map { addresses.contains($0.address) } ?? false }.map(\.id) + [server.id])

        if everywhere, syncOn {
            try mark(ids)
            if let problem = try refresh().first { throw problem }
            return
        }

        var seen = stored.seen
        let earlier = ids.reduce(into: Set<ServerAddress>()) { $0.formUnion(seen[$1.uuidString]?.addresses ?? []) }
        let stillUsed = Set(visible(stored).filter { !ids.contains($0.id) }.map(\.address))
        let unused = addresses.union(earlier).subtracting(stillUsed)
        for address in unused {
            if let problem = deleteLogin(address) { throw problem }
        }
        let pinProblem = unused.compactMap(deletePin).first

        if !everywhere { hidden = hidden.union(ids) }
        // Before the items, otherwise an interruption would look like a server that vanished.
        for id in ids { seen[id.uuidString] = nil }
        try writeSeen(seen)
        for id in ids { try delete(id, synchronizable: false) }
        try reload()
        if let pinProblem { throw pinProblem }
    }

    // MARK: Switching sync

    private func copySyncedServers() throws(ServerListError) {
        let stored = try readAll()
        let copied = visible(stored).filter { server in stored.items.contains { $0.id == server.id && $0.isSynced } }
        // First, because a copy that differs from what was last seen counts as changed here.
        var seen = stored.seen
        for server in copied { seen[server.id.uuidString, default: Seen(server)].see(server) }
        try writeSeen(seen)
        for server in copied {
            if let local = stored.items.first(where: { $0.id == server.id && !$0.isSynced }) {
                try write(server.name, server.address, to: local)
            } else {
                try insert(server, synced: false)
            }
        }
    }

    /// Only adds and changes. The local copies go in the reload that follows, once every server is safely synced.
    private func shareLocalServers() throws(ServerListError) {
        let stored = try readAll()
        let items = stored.items.filter { !stored.marks.contains($0.id) }
        var shared = Set(items.filter { $0.isSynced && !hidden.contains($0.id) }.compactMap { $0.record?.address })
        for item in items where !item.isSynced {
            guard let server = item.record else { continue }
            if let synced = items.first(where: { $0.isSynced && $0.id == item.id }) {
                if isChangedHere(server, stored.seen) { try overwrite(synced, with: server) }
            } else if shared.insert(server.address).inserted {
                try insert(server, synced: true)
            }
        }
    }

    private func isChangedHere(_ local: ServerRecord, _ seen: SeenServers) -> Bool {
        seen[local.id.uuidString].map { $0.record != local } ?? false
    }

    /// Leaves a damaged item alone, a newer version of the app may have written it.
    private func overwrite(_ synced: Item, with local: ServerRecord) throws(ServerListError) {
        guard let record = synced.record, record != local else { return }
        try write(local.name, local.address, to: synced)
    }

    // MARK: Bringing everything in line

    /// Reads the list and finishes what other devices, or an interruption, left to do. What fails is returned
    /// and tried again next time.
    private func refresh() throws(ServerListError) -> [ServerListError] {
        // Before the first unlock after a restart, settings can read as missing.
        syncOn = Self.storedSync(defaults)
        var stored = try readAll()
        let before = stored.seen
        var problems: [ServerListError] = []

        let removed = takeOutMarked(&stored, &problems)
        if syncOn { mergeLocalCopies(&stored, &problems) }
        keepVanished(&stored, &problems)
        servers = visible(stored)
        forget(removed, &stored, &problems)

        for server in servers {
            let id = server.id.uuidString
            stored.seen[id, default: Seen(server)].addresses.insert(server.address)
            // While there is a local item, this has to stay what the synced one was, to notice local changes.
            if !stored.items.contains(where: { $0.id == server.id && !$0.isSynced }) { stored.seen[id]?.record = server }
        }
        for id in hidden { stored.seen[id.uuidString] = nil }
        if stored.seen != before { try writeSeen(stored.seen) }
        return problems
    }

    /// Deletes the items of marked servers. Returns the IDs whose logins have to go.
    private func takeOutMarked(_ stored: inout Stored, _ problems: inout [ServerListError]) -> Set<UUID> {
        // With sync off, a marked server stays here. One that is gone already still needs its login deleted.
        let present = Set(stored.items.map(\.id))
        let removed = syncOn ? stored.marks : stored.marks.subtracting(present)
        for item in stored.items where removed.contains(item.id) {
            // For the next try, in case the login cannot be deleted now.
            if let record = item.record { stored.seen[item.id.uuidString, default: Seen(record)].addresses.insert(record.address) }
            do throws(ServerListError) {
                try delete(item.id, synchronizable: kSecAttrSynchronizableAny)
            } catch {
                problems.append(error)
            }
        }
        stored.items.removeAll { removed.contains($0.id) }
        return removed
    }

    /// Local items whose server is synced as well: left from the last switch, or kept while it was missing.
    private func mergeLocalCopies(_ stored: inout Stored, _ problems: inout [ServerListError]) {
        for local in stored.items where !local.isSynced {
            guard let record = local.record else { continue }
            let synced = stored.items.filter { $0.isSynced && $0.record != nil && !hidden.contains($0.id) }
            guard let match = synced.first(where: { $0.id == local.id }) ?? synced.first(where: { $0.record?.address == record.address })
            else { continue }
            do throws(ServerListError) {
                if match.id != local.id {
                    // One entry for both, or the deleted one would count as vanished.
                    let addresses = stored.seen.removeValue(forKey: local.id.uuidString)?.addresses ?? []
                    if let twin = match.record {
                        stored.seen[match.id.uuidString, default: Seen(twin)].addresses.formUnion(addresses)
                    }
                } else if isChangedHere(record, stored.seen) {
                    try overwrite(match, with: record)
                    stored.items = stored.items.map { $0.id == match.id && $0.isSynced ? Item(id: $0.id, isSynced: true, record: record) : $0 }
                }
                try delete(local.id, synchronizable: false)
                stored.items.removeAll { $0.id == local.id && !$0.isSynced }
            } catch {
                problems.append(error)
            }
        }
    }

    /// Gone without a mark means trouble with iCloud, not a removed server.
    private func keepVanished(_ stored: inout Stored, _ problems: inout [ServerListError]) {
        let present = Set(stored.items.map(\.id))
        for server in stored.seen.values.map(\.record)
        where !present.contains(server.id) && !stored.marks.contains(server.id) && !hidden.contains(server.id) {
            do throws(ServerListError) {
                try insert(server, synced: false)
            } catch {
                problems.append(error)
            }
            stored.items.append(Item(id: server.id, isSynced: false, record: server))
        }
    }

    /// Deletes logins and pins of removed servers, except where another server has the same address.
    private func forget(_ removed: Set<UUID>, _ stored: inout Stored, _ problems: inout [ServerListError]) {
        var stillUsed = Set(servers.map(\.address))
        for item in stored.items where item.record == nil {
            stillUsed.formUnion(stored.seen[item.id.uuidString]?.addresses ?? [])
        }
        for id in removed.map(\.uuidString) {
            guard let addresses = stored.seen[id]?.addresses.subtracting(stillUsed) else { continue }
            let left = addresses.filter { address in
                let failures = [deleteLogin(address), deletePin(address)].compactMap(\.self)
                problems += failures
                return !failures.isEmpty
            }
            if left.isEmpty { stored.seen[id] = nil } else { stored.seen[id]?.addresses = left }
        }
    }

    private func deleteLogin(_ address: ServerAddress) -> ServerListError? {
        do throws(CredentialError) {
            try credentials.delete(for: address)
            return nil
        } catch {
            return .login(error)
        }
    }

    private func deletePin(_ address: ServerAddress) -> ServerListError? {
        do throws(CertificatePinError) {
            try pins.remove(for: address)
            return nil
        } catch {
            return .pin(error)
        }
    }

    // MARK: Settings, nothing secret and no addresses

    private static let syncKey = "serverListSync"
    private static let hiddenKey = "hiddenServerIDs"

    private static func storedSync(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: syncKey) as? Bool ?? true
    }

    private var hidden: Set<UUID> {
        get { Set((defaults.stringArray(forKey: Self.hiddenKey) ?? []).compactMap(UUID.init(uuidString:))) }
        set { defaults.set(newValue.map(\.uuidString).sorted(), forKey: Self.hiddenKey) }
    }

    // MARK: Keychain

    private struct Item {
        let id: UUID
        let isSynced: Bool
        /// Nil if the data cannot be read or names another ID.
        let record: ServerRecord?
    }

    /// What this device last knew about a server.
    private struct Seen: Codable, Equatable {
        /// The synced version, or the first one for a server that never synced.
        var record: ServerRecord
        /// All addresses it had here, each may have a login and a pin.
        var addresses: Set<ServerAddress>

        init(_ record: ServerRecord) {
            self.record = record
            addresses = [record.address]
        }

        mutating func see(_ record: ServerRecord) {
            self.record = record
            addresses.insert(record.address)
        }
    }

    private typealias SeenServers = [String: Seen]

    private struct Stored {
        var items: [Item]
        /// IDs removed from all devices.
        let marks: Set<UUID>
        var seen: SeenServers
    }

    private static let service = "de.superuser404.Carnelian.servers"
    private static let markService = "de.superuser404.Carnelian.removed-servers"

    private func isOwn(_ item: Item) -> Bool { syncOn || !item.isSynced }

    private func visible(_ stored: Stored) -> [ServerRecord] {
        let hidden = hidden
        // Every device has to pick the same one of two servers with the same address. A marked one comes last,
        // it goes as soon as sync is on.
        func rank(_ item: Item) -> (Int, Int, String) {
            (stored.marks.contains(item.id) ? 1 : 0, item.isSynced ? 0 : 1, item.id.uuidString)
        }
        let candidates = stored.items
            .filter { isOwn($0) && !hidden.contains($0.id) }
            .sorted { rank($0) < rank($1) }
            .compactMap(\.record)
        var chosen: [ServerRecord] = []
        for server in candidates where !chosen.contains(where: { $0.id == server.id || $0.address == server.address }) {
            chosen.append(server)
        }
        return chosen.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }

    /// A locked keychain can answer a search with "nothing found". The list of seen servers is read before
    /// and after with the same protection, so an empty answer counts only while the keychain is open.
    private func readAll() throws(ServerListError) -> Stored {
        let seen = try readSeen()
        let found = try search(query(nil, synchronizable: kSecAttrSynchronizableAny))
        let marks = try search(markQuery(nil))
        _ = try readSeen()

        let items = found.compactMap { attributes -> Item? in
            guard let account = attributes[kSecAttrAccount as String] as? String, let id = UUID(uuidString: account) else { return nil }
            let record = (attributes[kSecValueData as String] as? Data)
                .flatMap { try? JSONDecoder().decode(ServerRecord.self, from: $0) }
            return Item(
                id: id,
                isSynced: attributes[kSecAttrSynchronizable as String] as? Bool ?? false,
                record: record?.id == id ? record : nil
            )
        }
        return Stored(
            items: items,
            marks: Set(marks.compactMap { ($0[kSecAttrAccount as String] as? String).flatMap(UUID.init(uuidString:)) }),
            seen: seen
        )
    }

    private func search(_ query: [String: Any]) throws(ServerListError) -> [[String: Any]] {
        let wanted = [kSecReturnAttributes as String: true, kSecReturnData as String: true]
        let (status, found) = keychain.readAll(query.merging(wanted) { $1 })
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
        return found
    }

    /// All or nothing: a reload acts on every mark it finds.
    private func mark(_ ids: Set<UUID>) throws(ServerListError) {
        var written: [UUID] = []
        for id in ids {
            var item = markQuery(id)
            item[kSecValueData as String] = Data()
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            let status = keychain.add(item)
            if status == errSecDuplicateItem { continue }
            guard status == errSecSuccess else {
                for id in written {
                    let status = keychain.delete(markQuery(id))
                    if status != errSecSuccess { log("mark not taken back", .keychain(status)) }
                }
                throw .keychain(status)
            }
            written.append(id)
        }
    }

    private func markQuery(_ id: UUID?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.markService,
            kSecAttrSynchronizable as String: true,
        ]
        query[kSecAttrAccount as String] = id?.uuidString
        return query
    }

    private func delete(_ id: UUID, synchronizable: Any) throws(ServerListError) {
        let status = keychain.delete(query(id, synchronizable: synchronizable))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
    }

    private func insert(_ server: ServerRecord, synced: Bool) throws(ServerListError) {
        var item = query(server.id, synchronizable: synced)
        item[kSecValueData as String] = try encoded(server)
        // The strictest class that still syncs. The ThisDeviceOnly ones do not, and AfterFirstUnlock would
        // leave the list readable while the device is locked.
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let status = keychain.add(item)
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    private func write(_ name: String, _ address: ServerAddress, to item: Item) throws(ServerListError) {
        let data = try encoded(ServerRecord(id: item.id, name: name, address: address))
        let status = keychain.update(query(item.id, synchronizable: item.isSynced), with: [kSecValueData as String: data])
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    private func encoded(_ value: some Encodable) throws(ServerListError) -> Data {
        guard let data = try? JSONEncoder().encode(value) else { throw .keychain(errSecParam) }
        return data
    }

    private func query(_ id: UUID?, synchronizable: Any) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrSynchronizable as String: synchronizable,
        ]
        query[kSecAttrAccount as String] = id?.uuidString
        return query
    }

    /// This device's own copy of the list. Without it, a server and its login would be lost whenever iCloud
    /// takes the synced items away. In the keychain instead of the settings, because it holds addresses, and
    /// UserDefaults is a plain file that ends up in backups.
    private static let seenQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "de.superuser404.Carnelian.known-servers",
        kSecAttrAccount as String: "all",
        kSecAttrSynchronizable as String: false,
    ]

    private func readSeen() throws(ServerListError) -> SeenServers {
        let one = [kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne] as [String: Any]
        let (status, data) = keychain.read(Self.seenQuery.merging(one) { $1 })
        if status == errSecItemNotFound {
            // Writing it is also the proof that the keychain is open.
            try writeSeen([:])
            return [:]
        }
        guard status == errSecSuccess else { throw .keychain(status) }
        return data.flatMap { try? JSONDecoder().decode(SeenServers.self, from: $0) } ?? [:]
    }

    private func writeSeen(_ seen: SeenServers) throws(ServerListError) {
        let data = try encoded(seen)
        var status = keychain.update(Self.seenQuery, with: [kSecValueData as String: data])
        if status == errSecItemNotFound {
            status = keychain.add(Self.seenQuery.merging([
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]) { $1 })
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    private func log(_ event: StaticString, _ error: ServerListError) {
        let code: OSStatus? = switch error {
        case .keychain(let status), .login(.failed(let status)), .pin(.keychain(let status)): status
        case .login, .pin: nil
        }
        SafeLog.event(event, code: code.map(Int.init))
    }
}
