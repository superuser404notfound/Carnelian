import Foundation
import NetBirdKit
import Observation
import Security

nonisolated enum ServerListError: Error, Equatable {
    case keychain(OSStatus)
    case login(CredentialError)
    /// The certificate confirmed for a removed server or one of its switches is still stored. Everything else is
    /// done, and the next reload tries again.
    case pin(CertificatePinError)
    /// Other devices cannot be told while sync is off. Nothing was removed.
    case syncIsOff
    /// Another server in the list has this address. Nothing was changed.
    case addressInUse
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
/// - A sync switch that cannot be read never leads to a synced write.
///
/// iOS does not tell when a synced item arrives. Call `reload()` on launch and on every return to the app.
@Observable final class ServerListStore {
    private(set) var servers: [ServerRecord] = []
    private var earlierAddresses: [String: ServerAddress] = [:]
    /// The stored sync switch says neither on nor off. It counts as off, so servers that exist only as synced
    /// items are missing, and an empty list does not mean that there are none.
    private(set) var isSyncSwitchDamaged = false
    private var syncOn = false
    let readOnly, oldTokens: ServerFlags
    let dashboards: DashboardAddresses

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
        readOnly = ServerFlags(.readOnly, keychain: keychain)
        oldTokens = ServerFlags(.oldToken, keychain: keychain)
        dashboards = DashboardAddresses(keychain: keychain)
        self.defaults = defaults
        syncOn = (try? readSync()) ?? false
    }

    /// Keeps its old value if the keychain refuses, so a switch bound to it jumps back.
    var isSyncOn: Bool {
        get { syncOn }
        set {
            guard newValue != syncOn else { return }
            do throws(ServerListError) {
                try setSync(newValue)
            } catch {
                log("sync switch incomplete", error)
            }
        }
    }

    /// Writes the switch even if the value looks the same, which repairs a damaged one. With `false` the list stays
    /// as it is, so servers that exist only as synced items stay out of it.
    func setSync(_ isOn: Bool) throws(ServerListError) {
        if isOn { try shareLocalServers() } else { try copySyncedServers() }
        try writeSync(isOn)
        syncOn = isOn
        try reload()
    }

    /// Throws if the keychain cannot be read, and leaves the list as it was. An empty list means no servers.
    func reload() throws(ServerListError) {
        for problem in try refresh() { log("server list incomplete", problem) }
    }

    /// The same address again shows a hidden server again, and changes the name of one that is already there.
    /// With `keepingName` it keeps the name it had, for a caller who has no name from the user.
    /// Returns the server as it is in the list, which may have another ID.
    @discardableResult
    func add(_ server: ServerRecord, keepingName: Bool = false) throws(ServerListError) -> ServerRecord {
        let stored = try readAll()
        // A removed server that is still around is left to its mark.
        let found = resolved(stored).first { $0.record.address == server.address }
        let twins = (found?.ids ?? []).subtracting(stored.marks)
        var server = server
        if keepingName, let known = ([found?.record] + stored.items.map(\.record)).compactMap(\.self).first(where: { twins.contains($0.id) }) {
            server = ServerRecord(id: server.id, name: known.name, address: server.address)
        }
        var shown = twins
        if try !write(server.name, server.address, to: twins, stored) {
            // Under its old ID, a mark would remove it again. An ID in use belongs to another server.
            let isTaken = stored.marks.contains(server.id) || stored.items.contains { $0.id == server.id }
            let new = isTaken ? ServerRecord(id: UUID(), name: server.name, address: server.address) : server
            try insert(new, synced: syncOn)
            shown.insert(new.id)
        }
        // Synced twins as well while sync is off, or the server would vanish when it is turned on.
        hidden = hidden.subtracting(shown)
        try reload()
        return servers.first { $0.address == server.address } ?? server
    }

    /// A login stays with the address it was made for, a new address starts signed out.
    func update(_ server: ServerRecord) throws(ServerListError) {
        let stored = try readAll()
        let all = resolved(stored)
        guard let current = all.first(where: { $0.ids.contains(server.id) }) else { throw .keychain(errSecItemNotFound) }
        guard !all.contains(where: { $0.isListed && $0.record.address == server.address && $0.ids != current.ids })
        else { throw .addressInUse }
        // Twins move along, otherwise the one left behind would show up as a second server.
        guard try write(server.name, server.address, to: current.ids, stored) else { throw .keychain(errSecItemNotFound) }
        try reload()
        if current.record.address != server.address { confirmAddress(of: server) }
    }

    /// Deletes the login and the confirmed certificate on this device in both cases.
    ///
    /// `everywhere: false` only hides the server here, also after sync is turned on again. `everywhere: true`
    /// throws `.syncIsOff` while sync is off, because the other devices would not hear of it.
    ///
    /// After any other error with `everywhere: true` the removal may already be decided. The next reload
    /// finishes it.
    func remove(_ server: ServerRecord, everywhere: Bool) throws(ServerListError) {
        let stored = try readAll()
        guard syncOn || !everywhere else { throw .syncIsOff }

        // The caller's record can be older than the last sync, and another server may have its address by now.
        // So only the stored state decides which twins go too. Without them, one would take the server's place.
        let current = resolved(stored).first { $0.ids.contains(server.id) }
        let present = (current?.ids ?? []).union([server.id])
        // Also the ones that are not here now, or the server would be back with them.
        let absent = Set(present.flatMap { absorbed(by: stored.seen[$0.uuidString], at: current?.record.address, stored) }).subtracting(present)
        let ids = present.union(absent)

        if everywhere {
            // Only the entry of the listed server knows the absent ones, and it goes with its mark. So that comes last,
            // in case the app is stopped in between.
            let last = current?.record.id ?? server.id
            try mark(Array(absent) + present.subtracting([last]) + [last])
            if let problem = try refresh().first { throw problem }
            return
        }

        var seen = stored.seen
        let earlier = ids.reduce(into: Set<ServerAddress>()) { $0.formUnion(seen[$1.uuidString]?.addresses ?? []) }
        let unused = earlier.union([current?.record.address ?? server.address]).subtracting(usedAddresses(stored, without: ids))
        for address in unused {
            if let problem = deleteLogin(address) { throw problem }
        }
        // Noted first, because nothing else remembers the addresses of a server that is only hidden here.
        try writeLeftovers(readLeftovers().union(unused))
        let pinProblem = deleteLeftovers(except: usedAddresses(stored, without: ids)).first

        hidden = hidden.union(ids)
        // Before the items, otherwise an interruption would look like a server that vanished.
        for id in ids { seen[id.uuidString] = nil }
        try writeSeen(seen)
        for id in ids { try delete(id, synchronizable: false) }
        try reload()
        if let pinProblem { throw pinProblem }
    }

    /// Only those that would still belong to it. One that is here again is known by its own items, and one from an
    /// address the server has left is a server of its own if it comes back.
    private func absorbed(by seen: Seen?, at address: ServerAddress?, _ stored: Stored) -> [UUID] {
        (seen?.absorbed ?? [:]).filter { id, last in last == address && !stored.items.contains { $0.id == id } }.map(\.key)
    }

    /// Addresses whose login and pin have to stay. A damaged item counts with what was last known about it.
    private func usedAddresses(_ stored: Stored, without ids: Set<UUID> = []) -> Set<ServerAddress> {
        var used = Set(visible(stored).filter { !ids.contains($0.id) }.map(\.address))
        for item in stored.items where item.record == nil && !ids.contains(item.id) {
            used.formUnion(stored.seen[item.id.uuidString]?.addresses ?? [])
        }
        return used
    }

    /// The address this server had when the user last signed in or saw it here. Nil if it is still the same.
    func earlierAddress(of server: ServerRecord) -> ServerAddress? { earlierAddresses[server.id.uuidString] }

    /// Where this device may still have a login that goes with the server, besides its current address.
    func otherAddresses(of server: ServerRecord) -> [ServerAddress] {
        let all = (try? readSeen())?[server.id.uuidString]?.addresses ?? []
        return all.subtracting(servers.map(\.address)).subtracting([server.address]).sorted { $0.origin < $1.origin }
    }

    /// The user signed in at the new address, or chose it here.
    func confirmAddress(of server: ServerRecord) {
        guard earlierAddresses[server.id.uuidString] != nil else { return }
        do {
            var seen = try readSeen()
            seen[server.id.uuidString]?.earlier = nil
            try writeSeen(seen)
            earlierAddresses[server.id.uuidString] = nil
        } catch {
            SafeLog.event("new address not noted")
        }
    }

    // MARK: Switching sync

    private func copySyncedServers() throws(ServerListError) {
        let stored = try readAll()
        // A change made here and not merged yet has its local item already, and has to stay a change.
        let copied = visible(stored).filter { server in stored.items.contains { $0.isSynced && $0.record == server } }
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
        // A hidden local item is what an interrupted "remove here" left.
        var items = stored.items.filter { !stored.marks.contains($0.id) && ($0.isSynced || !hidden.contains($0.id)) }
        let locals = items.filter { !$0.isSynced }.compactMap(\.record)

        // Changes first: they can free an address that a new server has now.
        for server in locals where isChangedHere(server, stored.seen) {
            guard let index = items.firstIndex(where: { $0.isSynced && $0.id == server.id }) else { continue }
            items[index] = try overwritten(items[index], with: server)
        }
        let synced = items.filter(\.isSynced)
        var taken = Set(synced.filter { !hidden.contains($0.id) }.compactMap { $0.record?.address })
        for server in locals where !synced.contains(where: { $0.id == server.id }) {
            if taken.insert(server.address).inserted { try insert(server, synced: true) }
        }
    }

    private func isChangedHere(_ local: ServerRecord, _ seen: SeenServers) -> Bool {
        seen[local.id.uuidString].map { $0.record != local } ?? false
    }

    /// Leaves a damaged item alone, a newer version of the app may have written it.
    private func overwritten(_ synced: Item, with local: ServerRecord) throws(ServerListError) -> Item {
        guard let record = synced.record, record != local else { return synced }
        try write(local.name, local.address, to: synced)
        return Item(id: synced.id, isSynced: true, record: local)
    }

    // MARK: Bringing everything in line

    /// Reads the list and finishes what other devices, or an interruption, left to do. What fails is returned
    /// and tried again next time.
    private func refresh() throws(ServerListError) -> [ServerListError] {
        var stored = try readAll()
        let before = stored.seen
        var problems = stored.problems

        let removed = takeOutMarked(&stored, &problems)
        dropHiddenLeftovers(&stored, &problems)
        if syncOn { mergeLocalCopies(&stored, &problems) }
        servers = visible(stored)
        forget(removed, &stored, &problems)

        let present = Set(stored.items.map(\.id))
        for id in Array(stored.seen.keys) { stored.seen[id]?.release(present) }
        for listed in resolved(stored) where listed.isListed {
            let server = listed.record
            let id = server.id.uuidString
            stored.seen[id, default: Seen(server)].show(at: server.address)
            stored.seen[id]?.absorb(listed.ids.subtracting([server.id]), at: server.address)
            // While there is a local item, this has to stay what the synced one was, to notice local changes.
            if !stored.items.contains(where: { $0.id == server.id && !$0.isSynced }) { stored.seen[id]?.record = server }
        }
        for id in hidden { stored.seen[id.uuidString] = nil }
        if stored.seen != before { try writeSeen(stored.seen) }
        earlierAddresses = stored.seen.compactMapValues(\.earlier)
        problems += deleteLeftovers(except: usedAddresses(stored))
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

    /// What an interrupted "remove here" left. The user decided already.
    private func dropHiddenLeftovers(_ stored: inout Stored, _ problems: inout [ServerListError]) {
        for item in stored.items where !item.isSynced && hidden.contains(item.id) {
            drop(item, &stored, &problems)
        }
    }

    /// Local items whose server is synced as well: left from the last switch, or kept while it was missing.
    private func mergeLocalCopies(_ stored: inout Stored, _ problems: inout [ServerListError]) {
        // Same IDs first: a change made here can free an address that another local server has now.
        for local in stored.items where !local.isSynced {
            guard let record = local.record,
                  let index = stored.items.firstIndex(where: { $0.isSynced && $0.id == local.id && $0.record != nil })
            else { continue }
            do throws(ServerListError) {
                if isChangedHere(record, stored.seen) {
                    stored.items[index] = try overwritten(stored.items[index], with: record)
                }
                drop(local, &stored, &problems)
            } catch {
                problems.append(error)
            }
        }

        for server in resolved(stored) where server.isListed {
            // The synced one has to be at this address already. A change that could not be written is not.
            let synced = stored.items.filter {
                $0.isSynced && server.ids.contains($0.id) && !hidden.contains($0.id) && $0.record?.address == server.record.address
            }
            for local in stored.items where !local.isSynced && server.ids.contains(local.id) {
                // With a synced item of its own it is merged into that one, above or next time. Without the local one, a
                // change that could not be written would be lost.
                guard let twin = synced.first(where: { $0.id != local.id })?.record, let record = local.record,
                      !stored.items.contains(where: { $0.isSynced && $0.id == local.id && $0.record != nil })
                else { continue }
                // One entry for both, or the deleted one would count as vanished.
                let gone = stored.seen.removeValue(forKey: local.id.uuidString)
                stored.seen[twin.id.uuidString, default: Seen(twin)].absorb(record, gone)
                drop(local, &stored, &problems)
            }
        }
    }

    private func drop(_ local: Item, _ stored: inout Stored, _ problems: inout [ServerListError]) {
        do throws(ServerListError) {
            try delete(local.id, synchronizable: false)
            stored.items.removeAll { $0.id == local.id && !$0.isSynced }
        } catch {
            problems.append(error)
        }
    }

    /// Deletes logins and pins of removed servers, except where another server has the same address.
    private func forget(_ removed: Set<UUID>, _ stored: inout Stored, _ problems: inout [ServerListError]) {
        let stillUsed = usedAddresses(stored)
        for id in removed.map(\.uuidString) {
            guard let addresses = stored.seen[id]?.addresses.subtracting(stillUsed) else { continue }
            let left = addresses.filter { address in
                let failures = [deleteLogin(address), deleteSettings(address)].compactMap(\.self)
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

    /// What was set for the address on this device.
    private func deleteSettings(_ address: ServerAddress) -> ServerListError? {
        do throws(CertificatePinError) {
            try pins.remove(for: address)
            try readOnly.set(false, for: address)
            try oldTokens.set(false, for: address)
            try dashboards.remove(for: address)
            return nil
        } catch {
            return .pin(error)
        }
    }

    // MARK: Leftovers of servers that were removed only here

    /// Addresses whose certificate and switches still have to go.
    private static let leftoverQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "de.superuser404.Carnelian.leftover-settings",
        kSecAttrAccount as String: "all",
        kSecAttrSynchronizable as String: false,
    ]

    private func readLeftovers() throws(ServerListError) -> Set<ServerAddress> {
        let (status, data) = keychain.read(Self.leftoverQuery.merging([
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
        ]) { $1 })
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw .keychain(status) }
        // Damaged data must not stop a server from being removed.
        return data.flatMap { try? JSONDecoder().decode(Set<ServerAddress>.self, from: $0) } ?? []
    }

    private func writeLeftovers(_ addresses: Set<ServerAddress>) throws(ServerListError) {
        var status = keychain.delete(Self.leftoverQuery)
        if status == errSecItemNotFound { status = errSecSuccess }
        if status == errSecSuccess, !addresses.isEmpty {
            status = keychain.add(Self.leftoverQuery.merging([
                kSecValueData as String: try encoded(addresses),
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]) { $1 })
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    /// What has a server again by now belongs to that one.
    private func deleteLeftovers(except used: Set<ServerAddress>) -> [ServerListError] {
        do throws(ServerListError) {
            let before = try readLeftovers()
            guard !before.isEmpty else { return [] }
            var problems: [ServerListError] = []
            let left = before.subtracting(used).filter { address in
                guard let problem = deleteSettings(address) else { return false }
                problems.append(problem)
                return true
            }
            if left != before { try writeLeftovers(left) }
            return problems
        } catch {
            return [error]
        }
    }

    // MARK: Settings, nothing secret and no addresses

    private static let hiddenKey = "hiddenServerIDs"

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
        /// Where the list showed it last. Nil in entries from before this was noted.
        var shown: ServerAddress?
        /// Where the user knows it from, if it moved without them on this device.
        var earlier: ServerAddress?
        /// Other servers that count as this one, and the address they had. They may be gone here and come back. Nil in
        /// older entries.
        var absorbed: [UUID: ServerAddress]?

        init(_ record: ServerRecord) {
            self.record = record
            addresses = [record.address]
        }

        mutating func see(_ record: ServerRecord) {
            self.record = record
            addresses.insert(record.address)
        }

        mutating func show(at address: ServerAddress) {
            let last = shown ?? record.address
            if last != address { earlier = earlier ?? last }
            if earlier == address { earlier = nil }
            shown = address
            addresses.insert(address)
        }

        mutating func absorb(_ twin: ServerRecord, _ seen: Seen?) {
            addresses.formUnion(seen?.addresses ?? [])
            absorbed = (absorbed ?? [:]).merging(seen?.absorbed ?? [:]) { $1 }
            absorb([twin.id], at: twin.address)
        }

        mutating func absorb(_ twins: Set<UUID>, at address: ServerAddress) {
            for twin in twins { absorbed = (absorbed ?? [:]).merging([twin: address]) { $1 } }
        }

        /// They are here again and speak for themselves.
        mutating func release(_ present: Set<UUID>) { absorbed = absorbed?.filter { !present.contains($0.key) } }
    }

    private typealias SeenServers = [String: Seen]

    private struct Stored {
        var items: [Item]
        /// IDs removed from all devices.
        let marks: Set<UUID>
        var seen: SeenServers
        /// What reading could not put right. Tried again next time.
        var problems: [ServerListError] = []
    }

    private static let service = "de.superuser404.Carnelian.servers"
    private static let markService = "de.superuser404.Carnelian.removed-servers"

    private struct Resolved {
        /// The version that counts.
        let record: ServerRecord
        /// All servers at this address, hidden ones and, while sync is off, synced ones included.
        let ids: Set<UUID>
        let isListed: Bool
    }

    /// The stored items as the servers they stand for, one per address. The only place that decides which
    /// version of a server counts and which servers belong together. Whoever changes or removes a server has
    /// to ask here with fresh items, or it can hit another server that has the address by now.
    private func resolved(_ stored: Stored) -> [Resolved] {
        struct Version {
            let record: ServerRecord
            let isListed: Bool
            let rank: (Int, Int, String)
        }
        let hidden = hidden
        // While sync is on, a mark is about to remove these.
        let items = stored.items.filter { $0.record != nil && !(syncOn && stored.marks.contains($0.id)) }
        let versions = Dictionary(grouping: items, by: \.id).values.compactMap { items -> Version? in
            let synced = items.first(where: \.isSynced)?.record
            let local = items.first { !$0.isSynced }?.record
            let localCounts = local.map { synced == nil || !syncOn || isChangedHere($0, stored.seen) } ?? false
            guard let record = localCounts ? local : synced else { return nil }
            // Every device has to pick the same one of two servers with the same address. A marked one comes
            // last, it goes as soon as sync is on.
            return Version(
                record: record,
                isListed: (syncOn || local != nil) && !hidden.contains(record.id),
                rank: (stored.marks.contains(record.id) ? 1 : 0, syncOn && synced != nil ? 0 : 1, record.id.uuidString)
            )
        }
        return Dictionary(grouping: versions, by: \.record.address).values.compactMap { twins in
            let listed = twins.filter(\.isListed)
            guard let first = (listed.isEmpty ? twins : listed).min(by: { $0.rank < $1.rank }) else { return nil }
            return Resolved(record: first.record, ids: Set(twins.map(\.record.id)), isListed: !listed.isEmpty)
        }
    }

    private func visible(_ stored: Stored) -> [ServerRecord] {
        resolved(stored).filter(\.isListed).map(\.record).sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }

    /// Changes every item of these servers that this device may write. False if there is none.
    private func write(_ name: String, _ address: ServerAddress, to ids: Set<UUID>, _ stored: Stored) throws(ServerListError) -> Bool {
        let own = stored.items.filter { ids.contains($0.id) && $0.record != nil && (syncOn || !$0.isSynced) }
        // Local ones first: if the synced one fails, the change made here still counts and is merged later.
        for item in own.filter({ !$0.isSynced }) + own.filter(\.isSynced) { try write(name, address, to: item) }
        return !own.isEmpty
    }

    /// A locked keychain can answer a search with "nothing found". The list of seen servers is read before
    /// and after with the same protection, so an empty answer counts only while the keychain is open.
    /// Also brings `syncOn` up to date, nothing may be written before that.
    private func readAll() throws(ServerListError) -> Stored {
        let seen = try readSeen()
        let isOn = try readSync()
        if syncOn != isOn { syncOn = isOn }
        let found = try search(query(nil, synchronizable: kSecAttrSynchronizableAny))
        let marks = try search(markQuery(nil))
        _ = try readSeenData()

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
        var stored = Stored(
            items: items,
            marks: Set(marks.compactMap { ($0[kSecAttrAccount as String] as? String).flatMap(UUID.init(uuidString:)) }),
            seen: seen
        )
        try keepVanished(&stored)
        return stored
    }

    /// Gone without a mark means trouble with iCloud, not a removed server. Part of reading, because a vanished
    /// server is still in the list and has to count when another one is changed or removed.
    private func keepVanished(_ stored: inout Stored) throws(ServerListError) {
        let present = Set(stored.items.map(\.id))
        let gone = stored.seen.values.map(\.record).filter {
            !present.contains($0.id) && !stored.marks.contains($0.id) && !hidden.contains($0.id)
        }
        let before = stored.seen
        for server in gone.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            // Another server has taken over the address. It inherits the logins to clean up.
            if let heir = resolved(stored).first(where: { $0.isListed && $0.record.address == server.address })?.record {
                let gone = stored.seen.removeValue(forKey: server.id.uuidString)
                stored.seen[heir.id.uuidString, default: Seen(heir)].absorb(server, gone)
                continue
            }
            do throws(ServerListError) {
                try insert(server, synced: false)
            } catch {
                stored.problems.append(error)
            }
            stored.items.append(Item(id: server.id, isSynced: false, record: server))
        }
        if stored.seen != before { try writeSeen(stored.seen) }
    }

    private func search(_ query: [String: Any]) throws(ServerListError) -> [[String: Any]] {
        let wanted = [kSecReturnAttributes as String: true, kSecReturnData as String: true]
        let (status, found) = keychain.readAll(query.merging(wanted) { $1 })
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
        return found
    }

    /// If one fails, the others are taken back, because a reload acts on every mark it finds. That is no
    /// guarantee: a mark may have reached another device by then, and the server is removed there.
    private func mark(_ ids: [UUID]) throws(ServerListError) {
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
        guard let data = try readSeenData() else {
            // Writing it is also the proof that the keychain is open.
            try writeSeen([:])
            return [:]
        }
        // One damaged entry must not cost the others their login.
        guard let entries = try? JSONDecoder().decode([String: Readable<Seen>].self, from: data) else {
            SafeLog.event("known servers unreadable")
            return [:]
        }
        let seen = entries.compactMapValues(\.value).filter { $0.key == $0.value.record.id.uuidString }
        if seen.count < entries.count { SafeLog.event("known servers damaged", code: entries.count - seen.count) }
        return seen
    }

    private struct Readable<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: any Decoder) { value = try? Value(from: decoder) }
    }

    private func readSeenData() throws(ServerListError) -> Data? { try readOne(Self.seenQuery) }

    /// Nil only if there is no such item.
    private func readOne(_ query: [String: Any]) throws(ServerListError) -> Data? {
        let one = [kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne] as [String: Any]
        let (status, data) = keychain.read(query.merging(one) { $1 })
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw .keychain(status) }
        return data ?? Data()
    }

    private func writeSeen(_ seen: SeenServers) throws(ServerListError) {
        try writeOne(Self.seenQuery, encoded(seen))
    }

    private func writeOne(_ query: [String: Any], _ data: Data) throws(ServerListError) {
        var status = keychain.update(query, with: [kSecValueData as String: data])
        if status == errSecItemNotFound {
            status = keychain.add(query.merging([
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]) { $1 })
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    /// In the keychain because UserDefaults go when the app is deleted. After a reinstall, sync would be on
    /// again without the user's word.
    private static let syncQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "de.superuser404.Carnelian.server-sync",
        kSecAttrAccount as String: "sync",
        kSecAttrSynchronizable as String: false,
    ]

    /// On until the user turns it off. A damaged value counts as off, and stays until the user sets it again.
    private func readSync() throws(ServerListError) -> Bool {
        let data = try readOne(Self.syncQuery)
        let isOn = data.map { $0 == Data("on".utf8) } ?? true
        isSyncSwitchDamaged = !isOn && data != Data("off".utf8)
        return isOn
    }

    private func writeSync(_ isOn: Bool) throws(ServerListError) {
        try writeOne(Self.syncQuery, Data((isOn ? "on" : "off").utf8))
    }

    private func log(_ event: StaticString, _ error: ServerListError) {
        let code: OSStatus? = switch error {
        case .keychain(let status), .login(.failed(let status)), .pin(.keychain(let status)): status
        case .login, .pin, .syncIsOff, .addressInUse: nil
        }
        SafeLog.event(event, code: code.map(Int.init))
    }
}
