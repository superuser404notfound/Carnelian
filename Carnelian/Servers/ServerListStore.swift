import Foundation
import NetBirdKit
import Observation
import Security

nonisolated enum ServerListError: Error, Equatable {
    case keychain(OSStatus)
    /// The login could not be deleted, so the server was not removed either.
    case login(CredentialError)
}

/// The saved servers. Name and address sync through iCloud Keychain, logins never do.
///
/// Deleting a synced item deletes it on every device of the user. So that happens in one place only, in
/// `remove(_:everywhere: true)`. Everything else works with local copies and a local list of hidden servers:
/// - Sync off: each visible server gets a local copy and the synced items stay. Only local ones are shown.
/// - Sync on again: servers that are not synced yet are added, then the local copies go. Where both exist, the
///   synced one wins, because the other devices already use it.
///
/// iOS does not tell when a synced item arrives. Call `reload()` on launch and on every return to the app.
@Observable final class ServerListStore {
    private(set) var servers: [ServerRecord] = []
    private var syncOn = true

    @ObservationIgnored private let credentials: any CredentialStoring
    @ObservationIgnored private let keychain: any KeychainAccess
    @ObservationIgnored private let defaults: UserDefaults

    init(
        credentials: any CredentialStoring = CredentialStore(),
        keychain: any KeychainAccess = SystemKeychain(),
        defaults: UserDefaults = .standard
    ) {
        self.credentials = credentials
        self.keychain = keychain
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
        // Before the first unlock after a restart, settings can read as missing.
        syncOn = Self.storedSync(defaults)
        var (items, known) = try readAll()
        if syncOn { items = removingLeftovers(items) }
        let visible = visible(items)
        servers = visible
        try forgetRemovedServers(items, known)
    }

    /// The same address again shows a hidden server again, and changes the name of one that is already there.
    /// Returns the server as it is in the list, which may have another ID.
    @discardableResult
    func add(_ server: ServerRecord) throws(ServerListError) -> ServerRecord {
        let items = try readAll().items
        let twins = items.filter { $0.record?.address == server.address }
        let own = twins.filter(isOwn)
        if own.isEmpty {
            try insert(server, synced: syncOn)
        } else {
            for item in own { try write(server.name, server.address, to: item) }
        }
        // Synced twins as well while sync is off, or the server would vanish when it is turned on.
        let shown = Set(twins.map(\.id) + [server.id])
        hidden = hidden.subtracting(shown)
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

    /// Signs out on this device in both cases. `everywhere: false` only hides the server here.
    func remove(_ server: ServerRecord, everywhere: Bool) throws(ServerListError) {
        let (items, known) = try readAll()
        let addresses = Set(items.filter { $0.id == server.id }.compactMap { $0.record?.address } + [server.address])
        let ids = Set(items.filter { $0.record.map { addresses.contains($0.address) } ?? false }.map(\.id) + [server.id])

        let stillUsed = Set(visible(items).filter { !ids.contains($0.id) }.map(\.address))
        let earlier = ids.reduce(into: Set<ServerAddress>()) { $0.formUnion(known[$1.uuidString] ?? []) }
        do throws(CredentialError) {
            for address in addresses.union(earlier.subtracting(stillUsed)) { try credentials.delete(for: address) }
        } catch {
            throw .login(error)
        }

        if !everywhere { hidden = hidden.union(ids) }
        for id in ids {
            let scope: Any = everywhere ? kSecAttrSynchronizableAny : false
            let status = keychain.delete(query(id, synchronizable: scope))
            guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
        }
        try reload()
    }

    // MARK: Switching sync

    private func copySyncedServers() throws(ServerListError) {
        let items = try readAll().items
        for server in visible(items) where !items.contains(where: { $0.id == server.id && !$0.isSynced }) {
            try insert(server, synced: false)
        }
    }

    /// Only adds. The local copies go in the reload that follows, once every server is safely synced.
    private func shareLocalServers() throws(ServerListError) {
        let items = try readAll().items
        let synced = items.filter(\.isSynced)
        var shared = Set(synced.filter { !hidden.contains($0.id) }.compactMap { $0.record?.address })
        for case let server? in items.filter({ !$0.isSynced }).map(\.record) where shared.insert(server.address).inserted {
            // The ID is taken if one side changed the address while sync was off. Both servers stay then.
            let isTaken = synced.contains { $0.id == server.id }
            try insert(isTaken ? ServerRecord(id: UUID(), name: server.name, address: server.address) : server, synced: true)
        }
    }

    /// Local copies whose server is synced. Without this they would come back when another device removes it.
    private func removingLeftovers(_ items: [Item]) -> [Item] {
        let shared = items.filter { $0.isSynced && !hidden.contains($0.id) }.compactMap(\.record)
        return items.filter { item in
            guard !item.isSynced, let record = item.record,
                  shared.contains(where: { $0.id == record.id || $0.address == record.address })
            else { return true }
            let status = keychain.delete(query(item.id, synchronizable: false))
            return status != errSecSuccess
        }
    }

    // MARK: Servers removed on another device

    /// Deletes the logins of servers that are gone. `known` says which addresses each server had here, because
    /// after a relaunch nothing else remembers them.
    private func forgetRemovedServers(_ items: [Item], _ known: Known) throws(ServerListError) {
        // A damaged item is still there. A newer version of the app may be able to read it.
        let present = Set(items.map(\.id.uuidString))
        let damaged = Set(items.filter { $0.record == nil }.map(\.id.uuidString))
        var stillUsed = Set(servers.map(\.address))
        for id in damaged { stillUsed.formUnion(known[id] ?? []) }

        var kept: Known = [:]
        let hidden = Set(hidden.map(\.uuidString))
        for (id, addresses) in known where !hidden.contains(id) {
            if present.contains(id) {
                kept[id] = addresses
                continue
            }
            let left = addresses.subtracting(stillUsed).filter { address in
                do throws(CredentialError) {
                    try credentials.delete(for: address)
                    return false
                } catch {
                    log("login of a removed server not deleted", .login(error))
                    return true
                }
            }
            if !left.isEmpty { kept[id] = left }
        }
        for server in servers { kept[server.id.uuidString, default: []].insert(server.address) }
        if kept != known { try writeKnown(kept) }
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

    private typealias Known = [String: Set<ServerAddress>]

    private static let service = "de.superuser404.Carnelian.servers"

    private func isOwn(_ item: Item) -> Bool { syncOn || !item.isSynced }

    private func visible(_ items: [Item]) -> [ServerRecord] {
        let hidden = hidden
        // Every device has to pick the same one of two servers with the same address.
        let candidates = items
            .filter { isOwn($0) && !hidden.contains($0.id) }
            .sorted { ($0.isSynced ? 0 : 1, $0.id.uuidString) < ($1.isSynced ? 0 : 1, $1.id.uuidString) }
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

    /// A locked keychain can answer a search with "nothing found". The list of known servers is read before
    /// and after with the same protection, so an empty answer counts only while the keychain is open.
    private func readAll() throws(ServerListError) -> (items: [Item], known: Known) {
        let known = try readKnown()
        var search = query(nil, synchronizable: kSecAttrSynchronizableAny)
        search[kSecReturnAttributes as String] = true
        search[kSecReturnData as String] = true
        let (status, found) = keychain.readAll(search)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
        _ = try readKnown()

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
        return (items, known)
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

    /// In the keychain instead of the settings, because it holds addresses.
    private static let knownQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "de.superuser404.Carnelian.known-servers",
        kSecAttrAccount as String: "all",
        kSecAttrSynchronizable as String: false,
    ]

    private func readKnown() throws(ServerListError) -> Known {
        let one = [kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne] as [String: Any]
        let (status, data) = keychain.read(Self.knownQuery.merging(one) { $1 })
        if status == errSecItemNotFound {
            // Writing it is also the proof that the keychain is open.
            try writeKnown([:])
            return [:]
        }
        guard status == errSecSuccess else { throw .keychain(status) }
        return data.flatMap { try? JSONDecoder().decode(Known.self, from: $0) } ?? [:]
    }

    private func writeKnown(_ known: Known) throws(ServerListError) {
        let data = try encoded(known)
        var status = keychain.update(Self.knownQuery, with: [kSecValueData as String: data])
        if status == errSecItemNotFound {
            status = keychain.add(Self.knownQuery.merging([
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]) { $1 })
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    private func log(_ event: StaticString, _ error: ServerListError) {
        let code: OSStatus? = switch error {
        case .keychain(let status), .login(.failed(let status)): status
        case .login: nil
        }
        SafeLog.event(event, code: code.map(Int.init))
    }
}
