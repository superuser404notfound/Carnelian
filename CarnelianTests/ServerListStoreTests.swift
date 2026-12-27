import Foundation
import LocalAuthentication
import NetBirdKit
import Security
import Testing
@testable import Carnelian

private nonisolated let service = "de.superuser404.Carnelian.servers"
private nonisolated let login = StoredLogin(secret: "nbp_secret", tokenID: nil, expiresAt: nil)

/// One device: its keychain, its settings, and what iCloud Keychain does to it.
private final class Device {
    let keychain = FakeKeychain()
    let defaults: UserDefaults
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

    func remotelyRemoved(_ id: UUID) { _ = keychain.delete(query(id, synced: true)) }

    func records(synced: Bool) -> [ServerRecord] {
        keychain.items
            .filter { $0[kSecAttrService as String] as? String == service && $0[kSecAttrSynchronizable as String] as? Bool == synced }
            .compactMap { ($0[kSecValueData as String] as? Data).flatMap { try? JSONDecoder().decode(ServerRecord.self, from: $0) } }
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

/// Moved here while sync was off. Both addresses are real servers to somebody, so neither is dropped.
@Test func movedServerSurvivesTurningSyncOn() async throws {
    let device = try Device()
    var home = try record("Home", "old.example.com")
    try device.store.add(home)
    device.store.isSyncOn = false
    home.address = try ServerAddress(parsing: "new.example.com")
    try device.store.update(home)
    try device.credentials.save(login, for: home.address)
    device.store.isSyncOn = true

    #expect(Set(device.store.servers.map(\.address.host)) == ["old.example.com", "new.example.com"])
    #expect(Set(device.store.servers.map(\.id)).count == 2)
    #expect(try await device.hasLogin(home.address))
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
    #expect(throws: ServerListError.login(.failed(errSecIO))) { try device.store.remove(home, everywhere: true) }
    device.keychain.work()
    #expect(device.store.servers == [home])
    #expect(device.records(synced: true) == [home])
}

@Test func serverRemovedElsewhereTakesItsLoginAlong() async throws {
    let device = try Device()
    let (home, other) = (try record("Home", "nb.example.com"), try record("Other", "other.example.com"))
    try device.signIn(home)
    try device.signIn(other)
    device.remotelyRemoved(home.id)
    // Usually noticed on the next launch.
    device.relaunch()
    try device.store.reload()

    #expect(device.store.servers == [other])
    #expect(try await !device.hasLogin(home.address))
    #expect(try await device.hasLogin(other.address))
}

@Test func leftoverLoginIsDeletedOnTheNextTry() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    device.remotelyRemoved(home.id)
    device.keychain.fail { call, _ in call == .delete ? errSecIO : nil }
    try device.store.reload()
    #expect(device.store.servers.isEmpty)
    device.keychain.work()
    #expect(try await device.hasLogin(home.address))
    try device.store.reload()
    #expect(try await !device.hasLogin(home.address))
}

@Test func reAddedElsewhereKeepsTheLogin() async throws {
    let device = try Device()
    let home = try record("Home", "nb.example.com")
    try device.signIn(home)
    device.remotelyRemoved(home.id)
    let again = try record("Again", "nb.example.com")
    try device.arrives(again)
    try device.store.reload()
    #expect(device.store.servers == [again])
    #expect(try await device.hasLogin(home.address))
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
    device.remotelyRemoved(home.id)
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
    device.remotelyRemoved(home.id)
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

/// The real keychain, with its own settings. The simulator has no iCloud, so nothing leaves it.
@Suite(.serialized) struct SystemServerListTests {
    @Test func systemKeychainKeepsServers() throws {
        let suite = "SystemServerListTests"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let make = { ServerListStore(credentials: CredentialStore(), keychain: SystemKeychain(), defaults: defaults) }
        let home = try record("Home", "server-test.invalid")
        let store = make()
        defer { try? store.remove(home, everywhere: true) }

        try store.add(home)
        #expect(stored(home, synced: true) == errSecSuccess)
        #expect(stored(home, synced: false) == errSecItemNotFound)
        let again = make()
        try again.reload()
        #expect(again.servers == [home])

        store.isSyncOn = false
        #expect(stored(home, synced: true) == errSecSuccess)
        #expect(stored(home, synced: false) == errSecSuccess)
        var renamed = home
        renamed.name = "Mine"
        try store.update(renamed)
        #expect(store.servers == [renamed])
        store.isSyncOn = true
        #expect(store.servers == [home])
        #expect(stored(home, synced: false) == errSecItemNotFound)

        try store.remove(home, everywhere: false)
        #expect(store.servers.isEmpty)
        #expect(stored(home, synced: true) == errSecSuccess)
        try store.add(home)
        try store.remove(home, everywhere: true)
        #expect(stored(home, synced: true) == errSecItemNotFound)
    }

    private func stored(_ record: ServerRecord, synced: Bool) -> OSStatus {
        SystemKeychain().read([
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: record.id.uuidString, kSecAttrSynchronizable as String: synced,
        ]).status
    }
}
