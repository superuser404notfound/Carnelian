import Foundation
import LocalAuthentication
import NetBirdKit
import Security
import Testing
@testable import Carnelian

private nonisolated let service = "de.superuser404.Carnelian.servers"
private nonisolated let markService = "de.superuser404.Carnelian.removed-servers"
private nonisolated let pinService = "de.superuser404.Carnelian.certificate-pins"
private nonisolated let switchService = "de.superuser404.Carnelian.server-sync"
private nonisolated let seenService = "de.superuser404.Carnelian.known-servers"
private nonisolated let login = StoredLogin(secret: "nbp_secret", tokenID: nil, expiresAt: nil)

/// One device: its keychain, its settings, and what iCloud Keychain does to it.
private final class Device {
    let keychain = FakeKeychain()
    private(set) var defaults: UserDefaults
    let credentials: CredentialStore
    private(set) var store: ServerListStore
    let suite = "ServerListStoreTests.\(UUID())"

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        credentials = CredentialStore(keychain: keychain, hasPasscode: { true })
        store = ServerListStore(credentials: credentials, keychain: keychain, defaults: defaults)
    }

    isolated deinit { defaults.removePersistentDomain(forName: suite) }

    func relaunch() { store = ServerListStore(credentials: credentials, keychain: keychain, defaults: defaults) }

    /// The settings go with the app, the keychain stays.
    func reinstall() throws {
        defaults.removePersistentDomain(forName: suite)
        defaults = try #require(UserDefaults(suiteName: suite))
        relaunch()
    }

    /// Writes the switch behind the store's back, as an interruption would leave it.
    func setSwitch(_ text: String) {
        var item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: switchService,
                                   kSecAttrAccount as String: "sync", kSecAttrSynchronizable as String: false]
        _ = keychain.delete(item)
        item[kSecValueData as String] = Data(text.utf8)
        keychain.insert(item)
    }

    var switchText: String? {
        keychain.items.first { $0[kSecAttrService as String] as? String == switchService }
            .flatMap { $0[kSecValueData as String] as? Data }.map { String(decoding: $0, as: UTF8.self) }
    }

    /// A local item at the end of the keychain, replacing an earlier one.
    func keepsLocally(_ record: ServerRecord) throws {
        _ = keychain.delete(query(record.id, synced: false))
        var item = query(record.id, synced: false)
        item[kSecValueData as String] = try JSONEncoder().encode(record)
        keychain.insert(item)
    }

    private func query(_ id: UUID, synced: Bool) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString, kSecAttrSynchronizable as String: synced]
    }

    func arrives(_ record: ServerRecord) throws {
        remotelyRemoved(record.id)
        var item = query(record.id, synced: true)
        item[kSecValueData as String] = try JSONEncoder().encode(record)
        keychain.insert(item)
    }

    /// Written by a newer version of the app, as far as this one can tell.
    func arrivesDamaged(_ id: UUID) {
        remotelyRemoved(id)
        var item = query(id, synced: true)
        item[kSecValueData as String] = Data("newer".utf8)
        keychain.insert(item)
    }

    /// Another device chose "remove from all devices".
    func markArrives(_ id: UUID) {
        keychain.insert([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: markService,
                         kSecAttrAccount as String: id.uuidString, kSecAttrSynchronizable as String: true,
                         kSecValueData as String: Data()])
    }

    var marks: Set<String> {
        Set(keychain.items.filter { $0[kSecAttrService as String] as? String == markService }
            .compactMap { $0[kSecAttrAccount as String] as? String })
    }

    func pin(_ address: ServerAddress) throws {
        try CertificatePins(keychain: keychain).confirm(String(repeating: "ab", count: 32), for: address)
    }

    func hasPin(_ address: ServerAddress) throws -> Bool {
        try CertificatePins(keychain: keychain).fingerprint(for: address) != nil
    }

    /// Gone without a mark: signed out of iCloud, iCloud data deleted, sync trouble.
    func remotelyRemoved(_ id: UUID) { _ = keychain.delete(query(id, synced: true)) }

    func records(synced: Bool) -> [ServerRecord] {
        keychain.items
            .filter { $0[kSecAttrService as String] as? String == service && $0[kSecAttrSynchronizable as String] as? Bool == synced }
            .compactMap { ($0[kSecValueData as String] as? Data).flatMap { try? JSONDecoder().decode(ServerRecord.self, from: $0) } }
    }

    var hidden: Set<String> { Set(defaults.stringArray(forKey: "hiddenServerIDs") ?? []) }

    var loginAccounts: Set<String> {
        Set(keychain.items.filter { ($0[kSecAttrService as String] as? String)?.contains(".logins") == true }
            .compactMap { $0[kSecAttrAccount as String] as? String })
    }

    /// Where each server is, listed or not. Right after a reload two versions only exist while sync is off,
    /// and then the local one counts.
    func addresses() -> [UUID: ServerAddress] {
        let pairs = (records(synced: true) + records(synced: false)).map { ($0.id, $0.address) }
        return Dictionary(pairs) { $1 }
    }

    /// The servers the list has to show, by address, worked out from the keychain and the settings alone. More than
    /// one means that any of them may stand for the server.
    func expected(syncOn: Bool? = nil) throws -> [ServerAddress: [ServerRecord]] {
        struct Known: Decodable { let record: ServerRecord }
        let isOn = syncOn ?? (switchText != "off")
        let items = keychain.items.filter { $0[kSecAttrService as String] as? String == service }
        let present = Set(items.compactMap { $0[kSecAttrAccount as String] as? String })
        let knownData = keychain.items.first { $0[kSecAttrService as String] as? String == seenService }?[kSecValueData as String] as? Data
        let known = try knownData.map { try JSONDecoder().decode([String: Known].self, from: $0).mapValues(\.record) } ?? [:]
        let synced = Dictionary(uniqueKeysWithValues: records(synced: true).map { ($0.id.uuidString, $0) })
        let local = Dictionary(uniqueKeysWithValues: records(synced: false).map { ($0.id.uuidString, $0) })

        var servers: [ServerAddress: [ServerRecord]] = [:]
        for id in present.subtracting(hidden) where !(isOn && marks.contains(id)) {
            // Only a change made here counts more than the synced version.
            let isChanged = local[id] != nil && known[id] != nil && local[id] != known[id]
            let record = isOn && !isChanged ? synced[id] ?? local[id] : local[id]
            if let record { servers[record.address, default: []].append(record) }
        }
        // Gone without a mark. Only the first one stays, and only if nobody else has the address.
        for id in known.keys.sorted() where !present.contains(id) && !hidden.contains(id) && !marks.contains(id) {
            let record = known[id]!
            if servers[record.address] == nil { servers[record.address] = [record] }
        }
        return servers
    }

    /// Takes over everything from another device and reloads.
    func become(_ other: Device) throws {
        keychain.setItems(other.keychain.items)
        defaults.set(other.hidden.sorted(), forKey: "hiddenServerIDs")
        relaunch()
        try store.reload()
    }

    func hasLogin(_ address: ServerAddress) async throws -> Bool {
        try await credentials.load(for: address, context: LAContext()) != nil
    }

    /// Added here and signed in.
    func signIn(_ record: ServerRecord) throws {
        try store.add(record)
        try credentials.save(login, for: record.address)
    }
}

private func record(_ name: String, _ address: String, id: UUID = UUID()) throws -> ServerRecord {
    ServerRecord(id: id, name: name, address: try ServerAddress(parsing: address))
}

@Test func serverItemHoldsNoSecret() throws {
    let device = try Device()
    try device.store.add(record("Home", "nb.example.com:8443"))

    let item = try #require(device.keychain.items.first { $0[kSecAttrService as String] as? String == service })
    #expect(item[kSecAttrSynchronizable as String] as? Bool == true)
    #expect(item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlocked as String)
    #expect(item[kSecAttrAccessControl as String] == nil)
    let data = try #require(item[kSecValueData as String] as? Data)
    let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(json.keys) == ["id", "name", "address"])
    #expect(Set(try #require(json["address"] as? [String: Any]).keys) == ["host", "port"])
    // Attributes sync too.
    let allowed = [kSecClass, kSecAttrService, kSecAttrAccount, kSecAttrSynchronizable, kSecAttrAccessible, kSecValueData]
    #expect(Set(item.keys) == Set(allowed.map { $0 as String }))
}

@Test func everythingButServersStaysHere() async throws {
    let device = try Device()
    let home = try record("Home", "192.168.1.10")
    try device.signIn(home)
    try CertificatePins(keychain: device.keychain).confirm(String(repeating: "ab", count: 32), for: home.address)

    let synced = device.keychain.items.filter { $0[kSecAttrSynchronizable as String] as? Bool != false }
    #expect(synced.count == 1)
    #expect(synced.first?[kSecAttrService as String] as? String == service)
    let services = device.keychain.items.compactMap { $0[kSecAttrService as String] as? String }
    #expect(services.count >= 3)
    #expect(Set(services).count == services.count)
}

@Test func serversComeBackAfterARelaunch() throws {
    let device = try Device()
    let (a, b) = (try record("b", "b.example.com"), try record("A", "a.example.com"))
    try device.store.add(a)
    try device.store.add(b)
    device.relaunch()
    #expect(device.store.servers.isEmpty)
    try device.store.reload()
    #expect(device.store.servers == [b, a])
    #expect(device.store.isSyncOn)
}

@Test func syncOffStaysLocal() throws {
    let device = try Device()
    device.store.isSyncOn = false
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    #expect(device.records(synced: false) == [home])
    #expect(device.records(synced: true).isEmpty)

    device.relaunch()
    #expect(!device.store.isSyncOn)
    try device.store.reload()
    #expect(device.store.servers == [home])
}

@Test func turningSyncOffKeepsTheOtherDevices() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    device.store.isSyncOn = false

    #expect(device.records(synced: true) == [home])
    #expect(device.records(synced: false) == [home])
    #expect(device.store.servers == [home])

    // Changes on either side no longer reach the other.
    var renamed = home
    renamed.name = "Mine"
    try device.store.update(renamed)
    #expect(device.records(synced: true) == [home])
    device.remotelyRemoved(home.id)
    try device.arrives(record("Other", "other.example.com"))
    try device.store.reload()
    #expect(device.store.servers == [renamed])
    #expect(try await device.hasLogin(home.address))
}

@Test func turningSyncOnAgainMakesNoDuplicates() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    device.store.isSyncOn = false
    let mine = try record("Mine", "mine.example.com")
    try device.store.add(mine)
    let twin = try record("Twin", "mine.example.com")
    try device.arrives(twin)
    let new = try record("New", "new.example.com")
    try device.store.add(new)

    device.store.isSyncOn = true
    #expect(device.store.isSyncOn)
    #expect(device.store.servers == [home, new, twin])
    #expect(Set(device.records(synced: true)) == [home, new, twin])
    #expect(device.records(synced: false).isEmpty)
}

@Test func changesMadeWhileSyncWasOffWin() async throws {
    let device = try Device()
    var (renamed, moved) = (try record("Home", "nb.example.com"), try record("Moved", "old.example.com"))
    let untouched = try record("Other", "other.example.com")
    for server in [renamed, moved, untouched] { try device.store.add(server) }
    device.store.isSyncOn = false

    renamed.name = "Renamed here"
    try device.store.update(renamed)
    moved.address = try ServerAddress(parsing: "new.example.com")
    try device.store.update(moved)
    try device.credentials.save(login, for: moved.address)
    device.relaunch()
    try device.store.reload()
    // Meanwhile elsewhere. The first one was changed on both sides.
    try device.arrives(record("Renamed there", "nb.example.com", id: renamed.id))
    let there = try record("Other, renamed there", "other.example.com", id: untouched.id)
    try device.arrives(there)
    try device.store.reload()
    device.store.isSyncOn = true

    #expect(device.store.isSyncOn)
    #expect(Set(device.store.servers) == [renamed, moved, there])
    #expect(Set(device.records(synced: true)) == [renamed, moved, there])
    #expect(device.records(synced: false).isEmpty)
    #expect(try await device.hasLogin(moved.address))
}

/// The synced item changed after the last reload, before the copy was made. That is no change made here.
@Test func copyOfANewerItemIsNoLocalChange() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    try device.arrives(record("Second", "nb.example.com", id: home.id))
    device.store.isSyncOn = false
    #expect(device.store.servers.map(\.name) == ["Second"])
    try device.arrives(record("Third", "nb.example.com", id: home.id))
    device.store.isSyncOn = true
    #expect(device.store.servers.map(\.name) == ["Third"])
}

@Test func failedSwitchChangesNothing() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    device.keychain.fail { call, _ in call == .add ? errSecIO : nil }
    device.store.isSyncOn = false
    #expect(device.store.isSyncOn)
    #expect(device.store.servers == [home])

    device.keychain.work()
    device.store.isSyncOn = false
    let mine = try record("Mine", "mine.example.com")
    try device.store.add(mine)
    device.keychain.fail { call, _ in call == .add ? errSecIO : nil }
    device.store.isSyncOn = true
    #expect(!device.store.isSyncOn)
    #expect(device.store.servers == [home, mine])
    #expect(Set(device.records(synced: false)) == [home, mine])
}

@Test func removeHereKeepsTheOthers() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    try device.store.remove(home, everywhere: false)

    #expect(device.records(synced: true) == [home])
    #expect(device.store.servers.isEmpty)
    #expect(try await !device.hasLogin(home.address))
    device.relaunch()
    try device.store.reload()
    #expect(device.store.servers.isEmpty)
}

@Test func addingAHiddenServerShowsItAgain() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    try device.store.remove(home, everywhere: false)

    let shown = try device.store.add(record("Office", "https://NB.example.com/"))
    #expect(shown == ServerRecord(id: home.id, name: "Office", address: home.address))
    #expect(device.store.servers == [shown])
    #expect(device.records(synced: true) == [shown])
}

/// The connect screens know no name, and a guessed one would replace the user's on all his devices.
@Test(arguments: [true, false]) func aHiddenServerCanKeepItsName(_ isSyncOn: Bool) throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    try device.store.remove(home, everywhere: false)
    device.store.isSyncOn = isSyncOn

    let shown = try device.store.add(record("nb.example.com", "nb.example.com"), keepingName: true)
    #expect(shown.name == "Home")
    #expect(device.store.servers == [shown])
    #expect(device.records(synced: true) == [home])
    device.store.isSyncOn = true
    #expect(device.store.servers == [home])

    let new = try device.store.add(record("new.example.com", "new.example.com"), keepingName: true)
    #expect(new.name == "new.example.com")
}

@Test func hiddenServerAddedWhileSyncIsOffStaysVisible() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    try device.store.remove(home, everywhere: false)
    device.store.isSyncOn = false
    #expect(device.store.servers.isEmpty)
    #expect(device.records(synced: false).isEmpty)
    try device.store.add(record("Again", "nb.example.com"))
    #expect(device.store.servers.map(\.name) == ["Again"])
    device.store.isSyncOn = true
    #expect(device.store.servers.map(\.address) == [home.address])
}

@Test func removeEverywhereDeletesTheSyncedItem() async throws {
    let device = try Device()
    let (home, twin) = (try record("Home", "nb.example.com"), try record("Twin", "nb.example.com"))
    let other = try record("Other", "other.example.com")
    try device.signIn(home)
    try device.arrives(twin)
    try device.signIn(other)
    try device.store.remove(home, everywhere: true)

    #expect(device.records(synced: true) == [other])
    #expect(device.store.servers == [other])
    #expect(try await !device.hasLogin(home.address))
    #expect(try await device.hasLogin(other.address))
}

@Test func failedSignOutKeepsTheServer() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    device.keychain.fail { call, _ in call == .delete ? errSecIO : nil }
    #expect(throws: ServerListError.login(.failed(errSecIO))) { try device.store.remove(home, everywhere: false) }
    device.keychain.work()
    #expect(device.store.servers == [home])
    #expect(device.records(synced: true) == [home])
}

@Test func removeEverywhereLeavesAMarkWithoutAnyDetail() throws {
    let device = try Device()
    let (home, twin) = (try record("Home", "nb.example.com"), try record("Twin", "nb.example.com"))
    try device.store.add(home)
    try device.arrives(twin)
    try device.store.remove(home, everywhere: true)

    #expect(device.marks == [home.id.uuidString, twin.id.uuidString])
    let marks = device.keychain.items.filter { $0[kSecAttrService as String] as? String == markService }
    let allowed = [kSecClass, kSecAttrService, kSecAttrAccount, kSecAttrSynchronizable, kSecAttrAccessible, kSecValueData]
    for mark in marks {
        #expect(mark[kSecAttrSynchronizable as String] as? Bool == true)
        #expect(mark[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlocked as String)
        #expect(Set(mark.keys).isSubset(of: Set(allowed.map { $0 as String })))
        let data = mark[kSecValueData as String] as? Data ?? Data()
        #expect(data.isEmpty)
    }
}

/// `goodMarks`: how many are written before one fails.
@Test(arguments: [0, 1]) func withoutAMarkNothingIsDeleted(goodMarks: Int) async throws {
    let device = try Device()
    let (home, twin) = (try record("Home", "nb.example.com"), try record("Twin", "nb.example.com"))
    try device.signIn(home)
    try device.arrives(twin)
    try device.store.reload()
    let shown = device.store.servers
    nonisolated(unsafe) var seen = 0
    device.keychain.fail { call, query in
        guard call == .add, query[kSecAttrService as String] as? String == markService else { return nil }
        defer { seen += 1 }
        return seen == goodMarks ? errSecIO : nil
    }
    #expect(throws: ServerListError.keychain(errSecIO)) { try device.store.remove(shown[0], everywhere: true) }
    device.keychain.work()
    try device.store.reload()

    #expect(device.marks.isEmpty)
    #expect(device.store.servers == shown)
    #expect(Set(device.records(synced: true)) == [home, twin])
    #expect(try await device.hasLogin(home.address))
}

@Test func reloadFinishesAnInterruptedRemoval() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    try device.pin(home.address)
    device.keychain.fail { call, _ in call == .delete ? errSecIO : nil }
    #expect(throws: ServerListError.self) { try device.store.remove(home, everywhere: true) }
    #expect(device.store.servers.isEmpty)
    #expect(device.records(synced: true) == [home])

    device.keychain.work()
    device.relaunch()
    try device.store.reload()
    #expect(device.records(synced: true).isEmpty)
    #expect(device.store.servers.isEmpty)
    #expect(try await !device.hasLogin(home.address))
    #expect(try !device.hasPin(home.address))
}

/// The mark and the deletion arrive separately and in any order.
@Test(arguments: [true, false]) func markTakesServerLoginAndPinAlong(recordIsGone: Bool) async throws {
    let device = try Device()
    let (home, other) = (try record("Home", "nb.example.com"), try record("Other", "other.example.com"))
    for server in [home, other] {
        try device.signIn(server)
        try device.pin(server.address)
    }
    if recordIsGone { device.remotelyRemoved(home.id) }
    device.markArrives(home.id)
    // Usually noticed on the next launch.
    device.relaunch()
    try device.store.reload()

    #expect(device.store.servers == [other])
    #expect(device.records(synced: true) == [other])
    #expect(device.records(synced: false).isEmpty)
    #expect(try await !device.hasLogin(home.address))
    #expect(try !device.hasPin(home.address))
    #expect(try await device.hasLogin(other.address))
    #expect(try device.hasPin(other.address))
}

@Test func goneWithoutAMarkStaysWithItsLogin() async throws {
    let device = try Device()
    let (home, other) = (try record("Home", "nb.example.com"), try record("Other", "other.example.com"))
    try device.signIn(home)
    try device.signIn(other)
    try device.pin(home.address)
    try device.store.remove(other, everywhere: false)
    device.remotelyRemoved(home.id)
    device.remotelyRemoved(other.id)
    device.relaunch()
    try device.store.reload()

    #expect(device.store.servers == [home])
    #expect(device.records(synced: false) == [home])
    #expect(device.records(synced: true).isEmpty)
    #expect(try await device.hasLogin(home.address))
    #expect(try device.hasPin(home.address))

    // iCloud is back, with a newer name.
    let newer = try record("Newer", "nb.example.com", id: home.id)
    try device.arrives(newer)
    try device.store.reload()
    #expect(device.store.servers == [newer])
    #expect(device.records(synced: false).isEmpty)

    // The mark can also come after the deletion was noticed.
    device.remotelyRemoved(home.id)
    try device.store.reload()
    #expect(device.store.servers == [newer])
    device.markArrives(home.id)
    try device.store.reload()
    #expect(device.store.servers.isEmpty)
    #expect(device.records(synced: false).isEmpty)
    #expect(try await !device.hasLogin(home.address))
}

@Test func failedRescueIsTriedAgain() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    device.remotelyRemoved(home.id)
    device.keychain.fail { call, _ in call == .add ? errSecIO : nil }
    try device.store.reload()
    #expect(device.store.servers == [home])
    device.keychain.work()
    try device.store.reload()
    #expect(device.records(synced: false) == [home])
}

@Test func markWinsOverARecordThatComesBack() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    try device.store.remove(home, everywhere: true)
    try device.arrives(home)
    try device.store.reload()
    #expect(device.store.servers.isEmpty)
    #expect(device.records(synced: true).isEmpty)
}

@Test func markCountsOnceSyncIsOnAgain() async throws {
    let device = try Device()
    var home = try record("Home", "nb.example.com")
    try device.signIn(home)
    device.store.isSyncOn = false
    device.remotelyRemoved(home.id)
    device.markArrives(home.id)
    home.name = "Changed here"
    try device.store.update(home)
    #expect(device.store.servers == [home])
    #expect(try await device.hasLogin(home.address))

    device.store.isSyncOn = true
    #expect(device.store.isSyncOn)
    #expect(device.store.servers.isEmpty)
    #expect(device.records(synced: true).isEmpty)
    #expect(device.records(synced: false).isEmpty)
    #expect(try await !device.hasLogin(home.address))
}

@Test func removedServerCanBeAddedAgain() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    try device.store.remove(home, everywhere: true)

    // Even if the caller hands in the old record.
    let again = try device.store.add(home)
    try device.credentials.save(login, for: home.address)
    #expect(again.id != home.id)
    device.relaunch()
    try device.store.reload()
    #expect(device.store.servers == [again])
    #expect(device.records(synced: true) == [again])
    #expect(try await device.hasLogin(home.address))
}

/// Removed elsewhere and added here again, both while sync was off here.
@Test func addedAgainWhileSyncWasOffStays() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    device.store.isSyncOn = false
    device.markArrives(home.id)
    device.remotelyRemoved(home.id)
    let again = try device.store.add(record("Again", "nb.example.com"))
    #expect(again.name == "Again")
    #expect(device.store.servers == [again])
    device.store.isSyncOn = true
    #expect(device.store.servers == [again])
    #expect(try await device.hasLogin(home.address))
}

@Test func removeEverywhereNeedsSync() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    try device.pin(home.address)
    device.store.isSyncOn = false
    #expect(throws: ServerListError.syncIsOff) { try device.store.remove(home, everywhere: true) }

    #expect(device.store.servers == [home])
    #expect(device.marks.isEmpty)
    #expect(device.records(synced: true) == [home])
    #expect(device.records(synced: false) == [home])
    #expect(try await device.hasLogin(home.address))
    #expect(try device.hasPin(home.address))
}

@Test func removedHereWithSyncOffStaysAwayOnceItIsOn() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    device.store.isSyncOn = false
    try device.store.remove(home, everywhere: false)
    device.store.isSyncOn = true

    #expect(device.store.isSyncOn)
    #expect(device.store.servers.isEmpty)
    #expect(device.records(synced: true) == [home])
    #expect(device.marks.isEmpty)
    #expect(try await !device.hasLogin(home.address))
}

/// The list still shows Home at an address that belongs to another server by now.
@Test(arguments: [true, false]) func removingWithAStaleRecordSparesTheNewServer(everywhere: Bool) async throws {
    let device = try Device()
    let home = try record("Home", "a.example.com")
    try device.signIn(home)
    try device.pin(home.address)
    try device.arrives(record("Home", "b.example.com", id: home.id))
    let new = try record("New", "a.example.com")
    try device.arrives(new)
    #expect(device.store.servers == [home])
    try device.store.remove(home, everywhere: everywhere)

    #expect(device.marks == (everywhere ? [home.id.uuidString] : []))
    #expect(device.store.servers == [new])
    #expect(device.records(synced: true).contains(new))
    #expect(try await device.hasLogin(new.address))
    #expect(try device.hasPin(new.address))
}

@Test func removingAVanishedServerSparesTheNewOne() async throws {
    let device = try Device()
    let home = try record("Home", "a.example.com")
    try device.signIn(home)
    device.remotelyRemoved(home.id)
    let new = try record("New", "a.example.com")
    try device.arrives(new)
    try device.store.remove(home, everywhere: true)
    #expect(device.marks == [home.id.uuidString])
    #expect(device.store.servers == [new])
    #expect(try await device.hasLogin(new.address))
}

/// A stale local copy at the old address must not drag along the server that lives there now.
@Test func updateFollowsTheSyncedRecord() throws {
    let device = try Device()
    let old = try record("Home", "a.example.com")
    try device.store.add(old)
    try device.keepsLocally(old)
    let home = try record("Home", "b.example.com", id: old.id)
    try device.arrives(home)
    let new = try record("New", "a.example.com")
    try device.arrives(new)
    try device.store.update(record("Renamed", "b.example.com", id: old.id))
    #expect(device.records(synced: true).contains(new))
    #expect(Set(device.store.servers.map(\.name)) == ["New", "Renamed"])
}

@Test func serverAtAFreedAddressIsSyncedToo() async throws {
    let device = try Device()
    var home = try record("Home", "a.example.com")
    try device.store.add(home)
    device.store.isSyncOn = false
    home.address = try ServerAddress(parsing: "b.example.com")
    try device.store.update(home)
    let new = try record("New", "a.example.com")
    try device.signIn(new)
    // Whichever comes first in the keychain.
    try device.keepsLocally(home)
    device.store.isSyncOn = true

    #expect(device.store.isSyncOn)
    #expect(device.store.servers == [home, new])
    #expect(Set(device.records(synced: true)) == [home, new])
    #expect(device.records(synced: false).isEmpty)
    #expect(try await device.hasLogin(new.address))
}

private enum Change: CaseIterable { case removeEverywhere, removeHere, update }

/// Home was kept here while iCloud was away and has moved since. Its old synced item is back, not merged yet.
@Test(arguments: Change.allCases) private func localMoveCountsBeforeItIsMerged(_ change: Change) async throws {
    let device = try Device()
    let old = try record("Home", "a.example.com")
    try device.signIn(old)
    device.remotelyRemoved(old.id)
    try device.store.reload()
    let home = try record("Home", "b.example.com", id: old.id)
    try device.store.update(home)
    try device.credentials.save(login, for: home.address)
    let new = try record("New", "a.example.com")
    try device.signIn(new)
    try device.pin(new.address)
    try device.arrives(old)
    #expect(device.store.servers == [home, new])

    let renamed = try record("Renamed", "b.example.com", id: old.id)
    switch change {
    case .removeEverywhere: try device.store.remove(home, everywhere: true)
    case .removeHere: try device.store.remove(home, everywhere: false)
    case .update: try device.store.update(renamed)
    }

    #expect(device.store.servers == (change == .update ? [new, renamed] : [new]))
    #expect(device.records(synced: true).contains(new))
    #expect(device.marks == (change == .removeEverywhere ? [home.id.uuidString] : []))
    #expect(try await device.hasLogin(new.address))
    #expect(try device.hasPin(new.address))
    #expect(try await device.hasLogin(home.address) == (change == .update))
}

@Test func addingAtAFreedAddressBeforeTheMergeMakesANewServer() throws {
    let device = try Device()
    let old = try record("Home", "a.example.com")
    try device.store.add(old)
    device.remotelyRemoved(old.id)
    try device.store.reload()
    let home = try record("Home", "b.example.com", id: old.id)
    try device.store.update(home)
    try device.arrives(old)
    let new = try record("New", "a.example.com")
    #expect(try device.store.add(new) == new)
    #expect(device.store.servers == [home, new])
    #expect(Set(device.records(synced: true)) == [home, new])
}

/// Found by the random test below: a vanished server was not known yet when another one was removed.
@Test func vanishedServerKeepsItsLoginWhenAnotherOneGoes() async throws {
    let device = try Device()
    let old = try record("Moved", "a.example.com")
    try device.signIn(old)
    let moved = try record("Moved", "b.example.com", id: old.id)
    try device.store.update(moved)
    let home = try record("Home", "a.example.com")
    try device.signIn(home)
    device.remotelyRemoved(home.id)
    try device.store.remove(moved, everywhere: false)
    #expect(device.store.servers == [home])
    #expect(try await device.hasLogin(home.address))
}

/// Also found by it: the vanished one of two servers at an address came back in place of the removed one.
@Test func vanishedTwinDoesNotReplaceTheRemovedServer() throws {
    let device = try Device()
    let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
    let first = try record("First", "a.example.com", id: ids[1])
    try device.store.add(first)
    let second = try record("Second", "a.example.com", id: ids[0])
    try device.arrives(second)
    try device.store.reload()
    device.remotelyRemoved(first.id)
    try device.store.remove(second, everywhere: true)
    #expect(device.store.servers.isEmpty)
    try device.store.reload()
    #expect(device.store.servers.isEmpty)
}

@Test func turningSyncOffKeepsAnUnmergedMove() throws {
    let device = try Device()
    let old = try record("Home", "a.example.com")
    try device.store.add(old)
    device.remotelyRemoved(old.id)
    try device.store.reload()
    let home = try record("Home", "b.example.com", id: old.id)
    try device.store.update(home)
    try device.arrives(old)
    device.store.isSyncOn = false
    #expect(device.store.servers == [home])
    device.store.isSyncOn = true
    #expect(device.store.servers == [home])
    #expect(device.records(synced: true) == [home])
}

/// Home moved here while iCloud was away. Its old synced item is back, and another device added a server at the new
/// address. The merge cannot write yet.
private func unmergedMove(_ device: Device) throws -> (old: ServerRecord, home: ServerRecord, twin: ServerRecord) {
    let old = try record("Home", "a.example.com")
    try device.store.add(old)
    device.remotelyRemoved(old.id)
    try device.store.reload()
    let home = try record("Home", "b.example.com", id: old.id)
    try device.store.update(home)
    let twin = try record("Twin", "b.example.com")
    try device.arrives(twin)
    return (old, home, twin)
}

private func failUpdates(_ device: Device) {
    device.keychain.fail { call, query in
        call == .update && query[kSecAttrService as String] as? String == service ? errSecIO : nil
    }
}

@Test func aFailedWriteDoesNotUndoAMove() throws {
    let device = try Device()
    let (old, home, _) = try unmergedMove(device)
    try device.arrives(old)
    failUpdates(device)
    try device.store.reload()
    #expect(device.store.servers.map(\.address) == [home.address])
    try device.store.reload()
    #expect(device.store.servers.map(\.address) == [home.address])

    device.keychain.work()
    try device.store.reload()
    #expect(device.store.servers.map(\.address) == [home.address])
    #expect(device.records(synced: true).contains(home))
    #expect(!device.records(synced: true).contains(old))
}

/// Its own synced item is the one to merge it into, not another server at the address.
@Test(arguments: [true, false]) func aLocalCopyNextToAReadableSyncedOneIsSkipped(isReadable: Bool) throws {
    let device = try Device()
    let (old, home, twin) = try unmergedMove(device)
    if isReadable { try device.arrives(old) } else { device.arrivesDamaged(old.id) }
    failUpdates(device)
    try device.store.reload()
    #expect(device.records(synced: false) == (isReadable ? [home] : []))

    device.keychain.work()
    try device.store.reload()
    #expect(device.records(synced: false).isEmpty)
    #expect(Set(device.records(synced: true)) == (isReadable ? [home, twin] : [twin]))
}

/// How a server ends up as part of another one at its address.
private enum Absorption: CaseIterable { case vanished, localCopy, neverShown }

/// Both at a.example.com, only the one that counts is still in the keychain.
private func absorbed(_ device: Device, _ way: Absorption) throws -> (gone: ServerRecord, heir: ServerRecord) {
    let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
    let gone = try record("Gone", "a.example.com", id: ids[1])
    let heir = try record("Heir", "a.example.com", id: ids[0])
    if way == .neverShown {
        try device.arrives(gone)
    } else {
        try device.store.add(gone)
        device.remotelyRemoved(gone.id)
        if way == .localCopy { try device.store.reload() }
    }
    try device.arrives(heir)
    try device.store.reload()
    device.remotelyRemoved(gone.id)
    try device.store.reload()
    #expect(device.store.servers == [heir])
    #expect(device.records(synced: false).isEmpty)
    return (gone, heir)
}

@Test(arguments: Absorption.allCases) private func removingEverywhereMarksAbsorbedTwinsToo(_ way: Absorption) throws {
    let device = try Device()
    let (gone, heir) = try absorbed(device, way)
    device.relaunch()
    try device.store.reload()
    try device.store.remove(heir, everywhere: true)
    #expect(device.marks == [gone.id.uuidString, heir.id.uuidString])

    // iCloud brings it back after all.
    try device.arrives(gone)
    try device.store.reload()
    #expect(device.store.servers.isEmpty)
    #expect(device.records(synced: true).isEmpty)
}

/// If the app is stopped in between, what is marked already goes. The note about the absent ones goes with the server.
@Test func theServerItselfIsMarkedLast() throws {
    let device = try Device()
    let ids = (0..<7).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
    let home = try record("Home", "a.example.com", id: ids[0])
    for id in ids { try device.arrives(record("Twin", "a.example.com", id: id)) }
    try device.arrives(home)
    try device.store.reload()
    let absent = ids[4...]
    for id in absent { device.remotelyRemoved(id) }
    try device.store.reload()
    try device.store.remove(home, everywhere: true)
    let marked = device.keychain.calls.filter { $0.call == .add && $0.query[kSecAttrService as String] as? String == markService }
        .compactMap { $0.query[kSecAttrAccount as String] as? String }
    #expect(marked.count == ids.count)
    #expect(Set(marked.prefix(absent.count)) == Set(absent.map(\.uuidString)))
    #expect(marked.last == home.id.uuidString)
}

@Test func removingHereHidesAbsorbedTwinsToo() throws {
    let device = try Device()
    let (gone, heir) = try absorbed(device, .vanished)
    try device.store.remove(heir, everywhere: false)
    try device.arrives(gone)
    try device.store.reload()
    #expect(device.store.servers.isEmpty)
    #expect(device.records(synced: true).contains(gone))
    #expect(device.marks.isEmpty)
}

/// It is a server of its own again, or the other one moved away from it.
@Test(arguments: [true, false]) func aTwinThatWentItsOwnWayIsNotMarked(itMoved: Bool) throws {
    let device = try Device()
    let (gone, heir) = try absorbed(device, .vanished)
    let own = try record("Own", "b.example.com", id: gone.id)
    let moved = try record("Heir", "b.example.com", id: heir.id)
    if itMoved {
        try device.arrives(own)
        try device.store.reload()
        #expect(Set(device.store.servers) == [heir, own])
    } else {
        try device.store.update(moved)
    }
    try device.store.remove(heir, everywhere: true)
    #expect(device.marks == [heir.id.uuidString])
    if !itMoved { try device.arrives(gone) }
    try device.store.reload()
    #expect(device.store.servers == [itMoved ? own : gone])
}

/// It was a server of its own for a while and is in no list now, so nothing but the note could connect the two.
@Test func aTwinThatWentItsOwnWayAndVanishedIsNotMarked() throws {
    let device = try Device()
    let (gone, heir) = try absorbed(device, .vanished)
    let own = try record("Own", "b.example.com", id: gone.id)
    try device.arrives(own)
    try device.store.reload()
    try device.store.remove(own, everywhere: false)
    device.remotelyRemoved(own.id)
    try device.store.remove(heir, everywhere: true)
    #expect(device.marks == [heir.id.uuidString])
}

private nonisolated struct FixedRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func id() -> UUID {
        var bytes = next()
        return withUnsafeBytes(of: &bytes) { UUID(uuid: ($0[0], $0[1], $0[2], $0[3], $0[4], $0[5], $0[6], $0[7], 0, 0, 0, 0, 0, 0, 0, 0)) }
    }
}

/// Every step but a removal is checked against the keychain as it was before. A removal may only touch the servers
/// at the address the list shows for it, which is taken from a copy of the device that has just reloaded.
@Test(.timeLimit(.minutes(1))) func everyStepDoesWhatTheKeychainSays() throws {
    var random = FixedRandom(state: 20_261_228)
    let hosts = ["a.example.com", "b.example.com", "c.example.com"]
    var removals = 0
    var refusals = 0
    for run in 0..<150 {
        let device = try Device()
        let copy = try Device()
        var ids: [UUID] = []
        var steps: [String] = []
        /// Every address a server ever had here.
        var places: [String: Set<ServerAddress>] = [:]

        func damaged() -> Set<String> {
            let readable = Set(device.records(synced: true).map(\.id.uuidString))
            return Set(device.keychain.items.filter {
                $0[kSecAttrService as String] as? String == service && $0[kSecAttrSynchronizable as String] as? Bool == true
            }.compactMap { $0[kSecAttrAccount as String] as? String }).subtracting(readable)
        }

        /// The list shows exactly these addresses, each with one of these servers.
        func check(_ expected: [ServerAddress: [ServerRecord]], names: Bool = true, unhides: Bool = false, _ step: () throws -> Void) rethrows {
            let (logins, marks, hidden, broken) = (device.loginAccounts, device.marks, device.hidden, damaged())
            try step()
            let comment: Comment = "run \(run): \(steps)"
            let servers = device.store.servers
            #expect(Set(servers.map(\.address)) == Set(expected.keys), comment)
            #expect(Set(servers.map(\.address)).count == servers.count, comment)
            for server in servers {
                let stored = device.records(synced: true) + device.records(synced: false)
                #expect(stored.contains(server), comment)
                #expect(expected[server.address]?.contains { $0.id == server.id && (!names || $0.name == server.name) } == true, comment)
            }
            #expect(device.loginAccounts.isSuperset(of: logins.intersection(servers.map(\.address.origin))), comment)
            #expect(device.marks == marks, comment)
            #expect(unhides ? device.hidden.isSubset(of: hidden) : device.hidden == hidden, comment)
            // Only a mark may take away what cannot be read.
            #expect(damaged().isSuperset(of: broken.subtracting(marks)), comment)
        }

        for _ in 0..<40 {
            let host = hosts.randomElement(using: &random)!
            let address = try ServerAddress(parsing: host)
            let listed = device.store.servers.randomElement(using: &random)
            switch Int.random(in: 0..<14, using: &random) {
            case 0, 1:
                let server = try record("N\(ids.count)", host, id: random.id())
                ids.append(server.id)
                steps.append("add \(server.id) \(host)")
                var expected = try device.expected()
                // One that was hidden here comes back under its own ID, and a marked one does not get the new name.
                let hidden = (device.records(synced: true) + device.records(synced: false)).filter {
                    $0.address == address && device.hidden.contains($0.id.uuidString)
                }
                expected[address, default: []] += hidden + [server]
                try check(expected, names: false, unhides: true) {
                    let added = try device.store.add(server)
                    #expect(added.name == server.name, "run \(run): \(steps)")
                }
                try device.credentials.save(login, for: address)
            case 2, 3:
                guard let listed else { continue }
                steps.append("move \(listed.id) \(host)")
                let moved = try record(listed.name, host, id: listed.id)
                var expected = try device.expected()
                let current = expected.first { $0.value.contains { $0.id == listed.id } }
                guard let current, current.key == address || expected[address] == nil else {
                    refusals += 1
                    let before = device.store.servers
                    #expect(throws: current == nil ? ServerListError.keychain(errSecItemNotFound) : .addressInUse, "run \(run): \(steps)") {
                        try device.store.update(moved)
                    }
                    #expect(device.store.servers == before, "run \(run): \(steps)")
                    try check(expected) { try device.store.reload() }
                    continue
                }
                expected[current.key] = nil
                expected[address] = current.value.map { ServerRecord(id: $0.id, name: listed.name, address: address) }
                try check(expected) { try device.store.update(moved) }
                try device.credentials.save(login, for: address)
            case 4, 5:
                let isKnown = Bool.random(using: &random)
                let id = isKnown ? ids.randomElement(using: &random) ?? random.id() : random.id()
                ids.append(id)
                steps.append("arrive \(id) \(host)")
                try device.arrives(record("R\(ids.count)", host, id: id))
            case 6:
                guard let id = ids.randomElement(using: &random) else { continue }
                steps.append("vanish \(id)")
                device.remotelyRemoved(id)
            case 7:
                steps.append("switch")
                let isOn = !device.store.isSyncOn
                var expected = try device.expected(syncOn: true)
                if !isOn {
                    // Marks count for nothing while sync is off.
                    for server in device.records(synced: false) where device.marks.contains(server.id.uuidString) && !device.hidden.contains(server.id.uuidString) {
                        expected[server.address, default: []].append(server)
                    }
                }
                check(expected) { device.store.isSyncOn = isOn }
                #expect(device.store.isSyncOn == isOn, "run \(run): \(steps)")
            case 8:
                steps.append("reload")
                try check(device.expected()) { try device.store.reload() }
            case 9:
                // iCloud is back: it has an older version of a server kept here, and one more at the same address.
                if device.store.isSyncOn, let kept = device.records(synced: false).randomElement(using: &random) {
                    steps.append("return \(kept.id) \(host)")
                    try device.arrives(record("R\(ids.count)", host, id: kept.id))
                    let twin = ServerRecord(id: random.id(), name: "T\(ids.count)", address: kept.address)
                    ids.append(twin.id)
                    try device.arrives(twin)
                }
                steps.append("reload without updates")
                failUpdates(device)
                try check(device.expected()) { try device.store.reload() }
                device.keychain.work()
            case 10:
                guard let id = ids.randomElement(using: &random) else { continue }
                steps.append("mark \(id)")
                if !device.marks.contains(id.uuidString) { device.markArrives(id) }
            case 11:
                guard let id = ids.randomElement(using: &random) else { continue }
                steps.append("damage \(id)")
                device.arrivesDamaged(id)
            default:
                guard let listed else { continue }
                let everywhere = device.store.isSyncOn && Bool.random(using: &random)
                steps.append("remove \(listed.id) everywhere: \(everywhere)")
                removals += 1

                try copy.become(device)
                let shown = copy.addresses()
                // The reload merges local twins into the server at their address, so they are missing in the copy.
                let merged = device.records(synced: false).filter { shown[$0.id] == nil }
                let address = shown[listed.id] ?? merged.first { $0.id == listed.id }?.address
                let twins = Array(shown.filter { $0.value == address }.keys) + merged.filter { $0.address == address }.map(\.id)
                let allowed = Set(twins + [listed.id])
                let others = copy.store.servers.filter { !allowed.contains($0.id) }
                let logins = device.loginAccounts
                let (marksBefore, hiddenBefore) = (device.marks, device.hidden)
                // Those that vanished and were at this address once may be marked or hidden as well.
                let present = Set(device.addresses().keys.map(\.uuidString))
                let absorbed = places.filter { id, places in !present.contains(id) && address.map(places.contains) == true }.keys
                try device.store.remove(listed, everywhere: everywhere)

                let names = Set(allowed.map(\.uuidString)).union(absorbed)
                let left = device.addresses()
                #expect(device.marks.subtracting(marksBefore).isSubset(of: names), "run \(run): \(steps)")
                #expect(device.hidden.subtracting(hiddenBefore).isSubset(of: names), "run \(run): \(steps)")
                #expect(shown.keys.allSatisfy { allowed.contains($0) || left[$0] == shown[$0] }, "run \(run): \(steps)")
                #expect(device.store.servers == others, "run \(run): \(steps)")
                let kept = logins.intersection(others.map(\.address.origin))
                #expect(device.loginAccounts.isSuperset(of: kept), "run \(run): \(steps)")
            }
            for server in device.records(synced: true) + device.records(synced: false) {
                places[server.id.uuidString, default: []].insert(server.address)
            }
        }
    }
    #expect(removals > 200)
    #expect(refusals > 20)
}

/// The switch says on, but the local servers were never shared.
@Test(arguments: [true, false]) func mergeKeepsTheServerAtAFreedAddress(updateFails: Bool) throws {
    let device = try Device()
    var home = try record("Home", "a.example.com")
    try device.store.add(home)
    device.store.isSyncOn = false
    home.address = try ServerAddress(parsing: "b.example.com")
    try device.store.update(home)
    let new = try record("New", "a.example.com")
    try device.store.add(new)
    try device.keepsLocally(home)
    device.setSwitch("on")
    if updateFails {
        device.keychain.fail { call, query in
            call == .update && query[kSecAttrService as String] as? String == service ? errSecIO : nil
        }
        try device.store.reload()
        #expect(device.records(synced: false).contains(new))
        device.keychain.work()
    }
    try device.store.reload()

    #expect(device.store.isSyncOn)
    #expect(device.store.servers == [home, new])
    #expect(device.records(synced: true) == [home])
    #expect(device.records(synced: false) == [new])
}

@Test(arguments: [true, false]) func interruptedRemovalIsNeverShared(turnOn: Bool) throws {
    let device = try Device()
    device.store.isSyncOn = false
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    device.keychain.fail { call, query in
        call == .delete && query[kSecAttrService as String] as? String == service ? errSecIO : nil
    }
    #expect(throws: ServerListError.keychain(errSecIO)) { try device.store.remove(home, everywhere: false) }
    #expect(device.records(synced: false) == [home])
    device.keychain.work()
    if turnOn { device.store.isSyncOn = true } else { try device.store.reload() }

    #expect(device.store.isSyncOn == turnOn)
    #expect(device.store.servers.isEmpty)
    #expect(device.records(synced: true).isEmpty)
    #expect(device.records(synced: false).isEmpty)
}

@Test func damagedEntryDoesNotTakeTheOthersAlong() async throws {
    let device = try Device()
    let (home, other) = (try record("Home", "nb.example.com"), try record("Other", "other.example.com"))
    try device.signIn(home)
    try device.signIn(other)
    let item = try #require(device.keychain.items.first { $0[kSecAttrService as String] as? String == seenService })
    let data = try #require(item[kSecValueData as String] as? Data)
    var entries = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    entries[other.id.uuidString] = ["record": 1]
    device.keychain.replaceData(with: try JSONSerialization.data(withJSONObject: entries), account: "all")
    device.remotelyRemoved(home.id)
    device.relaunch()
    try device.store.reload()

    #expect(device.store.servers == [home, other])
    #expect(device.records(synced: false) == [home])
    #expect(try await device.hasLogin(home.address))
}

@Test func addressOfAnotherServerIsRefused() throws {
    let device = try Device()
    let (home, other) = (try record("Home", "nb.example.com"), try record("Other", "other.example.com"))
    try device.store.add(home)
    try device.store.add(other)
    #expect(throws: ServerListError.addressInUse) {
        try device.store.update(record("Home", "other.example.com", id: home.id))
    }
    #expect(device.store.servers == [home, other])
    #expect(Set(device.records(synced: true)) == [home, other])
}

@Test func damagedServerAtTheAddressKeepsTheLogin() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    try device.pin(home.address)
    device.keychain.replaceData(with: Data("{}".utf8), account: home.id.uuidString)
    let twin = try record("Twin", "nb.example.com")
    try device.arrives(twin)
    try device.store.reload()
    #expect(device.store.servers == [twin])
    try device.store.remove(twin, everywhere: false)
    #expect(device.store.servers.isEmpty)
    #expect(try await device.hasLogin(home.address))
    #expect(try device.hasPin(home.address))
}

@Test func syncStaysOffAfterAReinstall() throws {
    let device = try Device()
    #expect(device.store.isSyncOn)
    device.store.isSyncOn = false
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    try device.reinstall()
    #expect(!device.store.isSyncOn)
    try device.store.reload()
    #expect(!device.store.isSyncOn)
    try device.store.add(record("Other", "other.example.com"))
    #expect(device.records(synced: true).isEmpty)

    let item = try #require(device.keychain.items.first { $0[kSecAttrService as String] as? String == switchService })
    #expect(item[kSecAttrSynchronizable as String] as? Bool == false)
    #expect(item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
}

@Test func unreadableSwitchWritesNothing() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    let before = device.keychain.items.count
    let locked: (FakeKeychain.Call, [String: Any]) -> OSStatus? = { call, query in
        call == .read && query[kSecAttrService as String] as? String == switchService ? errSecInteractionNotAllowed : nil
    }
    device.keychain.fail(locked)
    device.relaunch()
    #expect(!device.store.isSyncOn)
    #expect(throws: ServerListError.keychain(errSecInteractionNotAllowed)) { try device.store.reload() }
    #expect(throws: ServerListError.keychain(errSecInteractionNotAllowed)) {
        try device.store.add(record("Other", "other.example.com"))
    }
    device.store.isSyncOn = true
    #expect(!device.store.isSyncOn)
    #expect(device.keychain.items.count == before)

    device.keychain.work()
    try device.store.reload()
    #expect(device.store.isSyncOn)
    #expect(device.store.servers == [home])
}

@Test func damagedSwitchCountsAsOffAndStays() throws {
    let device = try Device()
    device.setSwitch("?")
    try device.store.reload()
    #expect(!device.store.isSyncOn)
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    #expect(device.records(synced: true).isEmpty)
    #expect(device.records(synced: false) == [home])
    #expect(device.switchText == "?")
    // Only the user changes it.
    device.store.isSyncOn = true
    #expect(device.switchText == "on")
    #expect(device.records(synced: true) == [home])
}

@Test(arguments: [true, false]) func failedPinRemovalIsReportedButStopsNothing(everywhere: Bool) async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    try device.pin(home.address)
    device.keychain.fail { call, query in
        call == .delete && query[kSecAttrService as String] as? String == pinService ? errSecIO : nil
    }
    #expect(throws: ServerListError.pin(.keychain(errSecIO))) { try device.store.remove(home, everywhere: everywhere) }
    #expect(device.store.servers.isEmpty)
    #expect(device.records(synced: true) == (everywhere ? [] : [home]))
    #expect(try await !device.hasLogin(home.address))
}

/// Nothing else remembers the address of a server that is only hidden here.
@Test func aLeftoverPinGoesWithTheNextReload() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    try device.pin(home.address)
    try device.store.readOnly.set(true, for: home.address)
    device.keychain.fail { call, query in
        call == .delete && query[kSecAttrService as String] as? String == pinService ? errSecIO : nil
    }
    #expect(throws: ServerListError.self) { try device.store.remove(home, everywhere: false) }
    device.relaunch()
    try device.store.reload()
    #expect(try device.hasPin(home.address))

    device.keychain.work()
    device.relaunch()
    try device.store.reload()
    #expect(try !device.hasPin(home.address))
    #expect(!device.store.readOnly.isOn(for: home.address))
    #expect(!device.keychain.items.contains { $0[kSecAttrService as String] as? String == "de.superuser404.Carnelian.leftover-settings" })
}

@Test func aLeftoverPinStaysIfTheServerIsBack() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    try device.pin(home.address)
    device.keychain.fail { call, query in
        call == .delete && query[kSecAttrService as String] as? String == pinService ? errSecIO : nil
    }
    #expect(throws: ServerListError.self) { try device.store.remove(home, everywhere: false) }
    device.keychain.work()
    try device.store.add(home)
    try device.pin(home.address)
    try device.store.reload()
    #expect(try device.hasPin(home.address))
}

@Test func removeHereTakesThePinAlong() throws {
    let device = try Device()
    let (home, other) = (try record("Home", "nb.example.com"), try record("Other", "other.example.com"))
    for server in [home, other] {
        try device.store.add(server)
        try device.pin(server.address)
    }
    try device.store.remove(home, everywhere: false)
    #expect(try !device.hasPin(home.address))
    #expect(try device.hasPin(other.address))
}

enum Removal: CaseIterable {
    case here, everywhere, byAMark, onALaterTry
}

/// Every way a server goes. The address of its dashboard says where invite links lead to, and must not wait for a new
/// server with the same address.
@Test(arguments: Removal.allCases) func theDashboardAddressGoesWithTheServer(_ way: Removal) throws {
    let device = try Device()
    let (home, other) = (try record("Home", "nb.example.com"), try record("Other", "other.example.com"))
    let dashboard = try ServerAddress(parsing: "dash.example.com")
    for server in [home, other] {
        try device.store.add(server)
        try device.store.dashboards.set(dashboard, for: server.address)
    }
    try device.store.reload()
    switch way {
    case .here: try device.store.remove(home, everywhere: false)
    case .everywhere: try device.store.remove(home, everywhere: true)
    case .byAMark:
        device.markArrives(home.id)
        try device.store.reload()
    case .onALaterTry:
        device.keychain.fail { call, query in
            call == .delete && query[kSecAttrService as String] as? String == "de.superuser404.Carnelian.dashboards" ? errSecIO : nil
        }
        #expect(throws: ServerListError.self) { try device.store.remove(home, everywhere: false) }
        #expect(try device.store.dashboards.address(for: home.address) == dashboard)
        device.keychain.work()
        device.relaunch()
        try device.store.reload()
    }
    #expect(try device.store.dashboards.address(for: home.address) == home.address)
    #expect(try device.store.dashboards.address(for: other.address) == dashboard)
}

/// The dashboard may have moved along, or the new address may be a server of somebody else. So it is asked again, and the
/// old answer goes with the server.
@Test func aNewServerAddressStartsWithoutADashboard() throws {
    let device = try Device()
    var home = try record("Home", "nb.example.com")
    let old = home.address
    try device.store.add(home)
    try device.store.dashboards.set(ServerAddress(parsing: "dash.example.com"), for: old)
    home.address = try ServerAddress(parsing: "new.example.com")
    try device.store.update(home)
    #expect(try device.store.dashboards.address(for: home.address) == home.address)
    try device.store.remove(home, everywhere: false)
    #expect(try device.store.dashboards.address(for: old) == old)
}

@Test func leftoverLoginIsDeletedOnTheNextTry() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    device.remotelyRemoved(home.id)
    device.markArrives(home.id)
    device.keychain.fail { call, _ in call == .delete ? errSecIO : nil }
    try device.store.reload()
    #expect(device.store.servers.isEmpty)
    device.keychain.work()
    #expect(try await device.hasLogin(home.address))
    // Turning sync off in between must not bring the server back.
    device.store.isSyncOn = false
    #expect(device.store.servers.isEmpty)
    #expect(try await !device.hasLogin(home.address))
}

@Test func anotherServerAtTheAddressKeepsLoginAndPin() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    try device.pin(home.address)
    device.remotelyRemoved(home.id)
    device.markArrives(home.id)
    let again = try record("Again", "nb.example.com")
    try device.arrives(again)
    try device.store.reload()
    #expect(device.store.servers == [again])
    #expect(try await device.hasLogin(home.address))
    #expect(try device.hasPin(home.address))
}

/// `emptyList`: the list reads as empty while single items report the lock.
@Test(arguments: [true, false]) func lockedKeychainRemovesNothing(emptyList: Bool) async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    device.keychain.fail { call, _ in call == .readAll && emptyList ? errSecItemNotFound : errSecInteractionNotAllowed }
    #expect(throws: ServerListError.keychain(errSecInteractionNotAllowed)) { try device.store.reload() }
    #expect(device.store.servers == [home])
    #expect(throws: ServerListError.self) { try device.store.add(record("Other", "other.example.com")) }

    device.relaunch()
    #expect(throws: ServerListError.keychain(errSecInteractionNotAllowed)) { try device.store.reload() }
    device.keychain.work()
    #expect(try await device.hasLogin(home.address))
    try device.store.reload()
    #expect(device.store.servers == [home])
}

/// The device locks between two calls.
@Test func lockDuringAReadRemovesNothing() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    nonisolated(unsafe) var isLocked = false
    device.keychain.fail { call, _ in
        if call == .readAll { isLocked = true; return errSecItemNotFound }
        return isLocked ? errSecInteractionNotAllowed : nil
    }
    #expect(throws: ServerListError.keychain(errSecInteractionNotAllowed)) { try device.store.reload() }
    device.keychain.work()
    #expect(device.store.servers == [home])
    #expect(try await device.hasLogin(home.address))
}

@Test func twinsAppearAsOneServer() throws {
    let device = try Device()
    let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
    let (a, b) = (try record("A", "nb.example.com", id: ids[1]), try record("B", "nb.example.com", id: ids[0]))
    try device.arrives(a)
    try device.arrives(b)
    try device.store.reload()
    #expect(device.store.servers == [b])

    // The other one must not show up when the visible one changes or goes.
    var moved = b
    moved.address = try ServerAddress(parsing: "new.example.com")
    try device.store.update(moved)
    #expect(device.store.servers == [moved])
    try device.store.remove(moved, everywhere: false)
    #expect(device.store.servers.isEmpty)
    #expect(device.records(synced: true).count == 2)
}

@Test func changedAddressDoesNotReuseTheLogin() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    let moved = try record("Home", "evil.example.com", id: home.id)
    try device.arrives(moved)
    try device.store.reload()

    #expect(device.store.servers == [moved])
    #expect(try await !device.hasLogin(moved.address))
    #expect(try await device.hasLogin(home.address))

    // Bound to the old address, but it goes with the server.
    device.markArrives(home.id)
    try device.store.reload()
    #expect(try await !device.hasLogin(home.address))
}

@Test func removingAMovedServerSignsOutOfBothAddresses() async throws {
    let device = try Device()
    var home = try record("Home", "nb.example.com")
    try device.signIn(home)
    home.address = try ServerAddress(parsing: "new.example.com")
    try device.store.update(home)
    try device.credentials.save(login, for: home.address)
    try device.store.remove(home, everywhere: false)
    #expect(try await !device.hasLogin(home.address))
    #expect(try await !device.hasLogin(ServerAddress(parsing: "nb.example.com")))
}

@Test func damagedItemIsSkipped() async throws {
    let device = try Device()
    let (home, other) = (try record("Home", "nb.example.com"), try record("Other", "other.example.com"))
    try device.signIn(home)
    try device.signIn(other)
    device.keychain.replaceData(with: Data(#"{"id":1}"#.utf8), account: home.id.uuidString)
    try device.store.reload()

    #expect(device.store.servers == [other])
    // Unreadable is not removed: a newer app version may have written it.
    #expect(try await device.hasLogin(home.address))
    #expect(device.keychain.items.contains { $0[kSecAttrAccount as String] as? String == home.id.uuidString })

    // Still known, so the login goes when the server does.
    device.markArrives(home.id)
    try device.store.reload()
    #expect(try await !device.hasLogin(home.address))
    #expect(try await device.hasLogin(other.address))
}

@Test func itemUnderAForeignIDIsSkipped() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.arrives(home)
    device.keychain.replaceData(with: try JSONEncoder().encode(record("Fake", "nb.example.com")), account: home.id.uuidString)
    try device.store.reload()
    #expect(device.store.servers.isEmpty)
}

@Test func settingsHoldNoAddress() throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.store.add(home)
    try device.store.remove(home, everywhere: false)
    device.store.isSyncOn = false
    let text = "\(device.defaults.persistentDomain(forName: device.suite) ?? [:])"
    #expect(text.contains(home.id.uuidString))
    #expect(!text.contains("example"))
    #expect(!text.contains("Home"))
}

/// The real keychain under other service names, so what a run of the app left there does not count.
private nonisolated struct TestKeychain: KeychainAccess {
    private let real = SystemKeychain()

    private func renamed(_ query: [String: Any]) -> [String: Any] {
        query.merging([kSecAttrService as String: "test.\(query[kSecAttrService as String] as? String ?? "")"]) { $1 }
    }

    func add(_ item: [String: Any]) -> OSStatus { real.add(renamed(item)) }
    func update(_ query: [String: Any], with changes: [String: Any]) -> OSStatus { real.update(renamed(query), with: changes) }
    func read(_ query: [String: Any]) -> (status: OSStatus, data: Data?) { real.read(renamed(query)) }
    func readAll(_ query: [String: Any]) -> (status: OSStatus, items: [[String: Any]]) { real.readAll(renamed(query)) }
    func delete(_ query: [String: Any]) -> OSStatus { real.delete(renamed(query)) }

    /// Also what a test that was stopped left behind.
    func clear() {
        for name in [service, markService, pinService, switchService, seenService] {
            _ = delete([
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: name,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            ])
        }
    }
}

/// The real keychain, with its own settings. The simulator has no iCloud, so nothing leaves it.
@Suite(.serialized) struct SystemServerListTests {
    @Test func systemKeychainKeepsServers() throws {
        let suite = "SystemServerListTests"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = TestKeychain()
        keychain.clear()
        defer { keychain.clear() }
        let make = { ServerListStore(credentials: CredentialStore(keychain: keychain), keychain: keychain, defaults: defaults) }
        let home = try record("Home", "server-test.invalid")
        let store = make()
        let mark: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: markService,
            kSecAttrAccount as String: home.id.uuidString, kSecAttrSynchronizable as String: true,
        ]
        try store.add(home)
        #expect(stored(home, synced: true) == errSecSuccess)
        #expect(stored(home, synced: false) == errSecItemNotFound)
        let again = make()
        try again.reload()
        #expect(again.servers == [home])

        store.isSyncOn = false
        #expect(stored(home, synced: true) == errSecSuccess)
        #expect(stored(home, synced: false) == errSecSuccess)
        #expect(!make().isSyncOn)
        var renamed = home
        renamed.name = "Mine"
        try store.update(renamed)
        #expect(store.servers == [renamed])
        store.isSyncOn = true
        #expect(make().isSyncOn)
        #expect(store.servers == [renamed])
        #expect(stored(home, synced: false) == errSecItemNotFound)

        try store.remove(home, everywhere: false)
        #expect(store.servers.isEmpty)
        #expect(stored(home, synced: true) == errSecSuccess)
        try store.add(home)
        try CertificatePins(keychain: keychain).confirm(String(repeating: "ab", count: 32), for: home.address)

        // Gone without a mark, as after signing out of iCloud.
        #expect(keychain.delete([
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: home.id.uuidString, kSecAttrSynchronizable as String: true,
        ]) == errSecSuccess)
        try store.reload()
        #expect(store.servers == [home])
        #expect(stored(home, synced: false) == errSecSuccess)

        try store.remove(home, everywhere: true)
        #expect(keychain.read(mark).status == errSecSuccess)
        #expect(stored(home, synced: false) == errSecItemNotFound)
        #expect(try CertificatePins(keychain: keychain).fingerprint(for: home.address) == nil)
        #expect(store.servers.isEmpty)
    }

    private func stored(_ record: ServerRecord, synced: Bool) -> OSStatus {
        TestKeychain().read([
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: record.id.uuidString, kSecAttrSynchronizable as String: synced,
        ]).status
    }
}

// MARK: - An address that changed elsewhere

@Test func aServerThatMovedElsewhereSaysWhereItWas() throws {
    let device = try Device()
    let home = try record("Home", "a.example.com")
    try device.signIn(home)
    #expect(device.store.earlierAddress(of: home) == nil)

    let moved = try record("Home", "b.example.com", id: home.id)
    try device.arrives(moved)
    try device.store.reload()
    #expect(device.store.earlierAddress(of: moved) == home.address)

    // A second move still names the one the user knows, also after a relaunch.
    let again = try record("Home", "c.example.com", id: home.id)
    try device.arrives(again)
    device.relaunch()
    try device.store.reload()
    #expect(device.store.earlierAddress(of: again) == home.address)

    device.store.confirmAddress(of: again)
    #expect(device.store.earlierAddress(of: again) == nil)
    device.relaunch()
    try device.store.reload()
    #expect(device.store.earlierAddress(of: again) == nil)
}

@Test func aServerThatMovedBackSaysNothing() throws {
    let device = try Device()
    let home = try record("Home", "a.example.com")
    try device.signIn(home)
    try device.arrives(record("Home", "b.example.com", id: home.id))
    try device.store.reload()
    try device.arrives(home)
    try device.store.reload()
    #expect(device.store.earlierAddress(of: home) == nil)
}

/// Moved by the user on this very device, or only renamed elsewhere.
@Test func ownChangesAndNamesSayNothing() throws {
    let device = try Device()
    let home = try record("Home", "a.example.com")
    try device.signIn(home)
    let moved = try record("Home", "b.example.com", id: home.id)
    try device.store.update(moved)
    #expect(device.store.earlierAddress(of: moved) == nil)
    let renamed = try record("Office", "b.example.com", id: home.id)
    try device.arrives(renamed)
    try device.store.reload()
    #expect(device.store.earlierAddress(of: renamed) == nil)
}

/// Entries from before this was noted.
@Test func anOldEntryStillCounts() throws {
    let device = try Device()
    let home = try record("Home", "a.example.com")
    try device.signIn(home)
    let index = try #require(device.keychain.items.firstIndex { $0[kSecAttrService as String] as? String == seenService })
    let data = try #require(device.keychain.items[index][kSecValueData as String] as? Data)
    #expect(!String(decoding: data, as: UTF8.self).contains("previous"))
    try device.arrives(record("Home", "b.example.com", id: home.id))
    try device.store.reload()
    #expect(device.store.servers.first.flatMap(device.store.earlierAddress) == home.address)
}
