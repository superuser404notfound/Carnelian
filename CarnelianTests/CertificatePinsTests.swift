import Foundation
import NetBirdKit
import Security
import Synchronization
import Testing
@testable import Carnelian

/// Keeps items by account and remembers every query as text.
private nonisolated final class FakeKeychain: KeychainAccess {
    private let items = Mutex<[String: Data]>([:])
    private let log = Mutex<[[String: String]]>([])
    let failure: OSStatus?

    init(failure: OSStatus? = nil) { self.failure = failure }

    var queries: [[String: String]] { log.withLock { $0 } }

    private func note(_ query: [String: Any]) -> String {
        let text = query.mapValues { "\($0)" }
        log.withLock { $0.append(text) }
        return text[kSecAttrAccount as String] ?? ""
    }

    func add(_ item: [String: Any]) -> OSStatus {
        let account = note(item)
        if let failure { return failure }
        let data = item[kSecValueData as String] as? Data
        items.withLock { $0[account] = data }
        return errSecSuccess
    }

    func update(_ query: [String: Any], with changes: [String: Any]) -> OSStatus {
        let account = note(query.merging(changes) { $1 })
        if let failure { return failure }
        let data = changes[kSecValueData as String] as? Data
        return items.withLock {
            guard $0[account] != nil else { return errSecItemNotFound }
            $0[account] = data
            return errSecSuccess
        }
    }

    func read(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        let account = note(query)
        if let failure { return (failure, nil) }
        let data = items.withLock { $0[account] }
        return (data == nil ? errSecItemNotFound : errSecSuccess, data)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        let account = note(query)
        if let failure { return failure }
        return items.withLock { $0.removeValue(forKey: account) } == nil ? errSecItemNotFound : errSecSuccess
    }
}

private let plain = String(repeating: "ab", count: 32)
private let shown = Array(repeating: "AB", count: 32).joined(separator: ":")
private let other = String(repeating: "cd", count: 32)

@Test func pinIsStoredReplacedAndRemoved() throws {
    let pins = CertificatePins(keychain: FakeKeychain())
    let address = try ServerAddress(parsing: "192.168.1.10")

    #expect(try pins.fingerprint(for: address) == nil)
    try pins.confirm(shown, for: address)
    #expect(try pins.fingerprint(for: address) == plain)
    try pins.confirm(other, for: address)
    #expect(try pins.fingerprint(for: address) == other)
    try pins.remove(for: address)
    #expect(try pins.fingerprint(for: address) == nil)
    try pins.remove(for: address)
}

@Test func pinBelongsToOneOrigin() throws {
    let pins = CertificatePins(keychain: FakeKeychain())
    try pins.confirm(plain, for: try ServerAddress(parsing: "nas.local"))

    #expect(try pins.fingerprint(for: try ServerAddress(parsing: "https://NAS.local/api")) == plain)
    #expect(try pins.fingerprint(for: try ServerAddress(parsing: "nas.local:8443")) == nil)
    #expect(try pins.fingerprint(for: try ServerAddress(parsing: "other.local")) == nil)
}

@Test func pinStaysOnThisDevice() throws {
    let keychain = FakeKeychain()
    let pins = CertificatePins(keychain: keychain)
    let address = try ServerAddress(parsing: "192.168.1.10")
    try pins.confirm(plain, for: address)
    try pins.confirm(other, for: address)
    _ = try pins.fingerprint(for: address)
    try pins.remove(for: address)

    #expect(keychain.queries.count == 5)
    for query in keychain.queries {
        #expect(query[kSecClass as String] == kSecClassGenericPassword as String)
        #expect(query[kSecAttrSynchronizable as String] == "false")
        #expect(query[kSecAttrAccount as String] == "https://192.168.1.10")
        #expect(query[kSecAttrAccessControl as String] == nil)
    }
    let writes = keychain.queries.filter { $0[kSecValueData as String] != nil }
    #expect(writes.count == 3)
    #expect(writes.allSatisfy {
        $0[kSecAttrAccessible as String] == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
    })
}

@Test func unreadableKeychainIsNotAMissingPin() throws {
    let pins = CertificatePins(keychain: FakeKeychain(failure: errSecInteractionNotAllowed))
    let address = try ServerAddress(parsing: "192.168.1.10")

    #expect(throws: CertificatePinError.keychain(errSecInteractionNotAllowed)) { try pins.fingerprint(for: address) }
    #expect(throws: CertificatePinError.keychain(errSecInteractionNotAllowed)) { try pins.confirm(plain, for: address) }
    #expect(throws: CertificatePinError.keychain(errSecInteractionNotAllowed)) { try pins.remove(for: address) }
}

/// Another call adds the item between our update and our add.
private nonisolated final class OvertakenKeychain: KeychainAccess {
    private let stored = Mutex<Data?>(nil)

    func add(_ item: [String: Any]) -> OSStatus {
        stored.withLock { $0 = Data("theirs".utf8) }
        return errSecDuplicateItem
    }

    func update(_ query: [String: Any], with changes: [String: Any]) -> OSStatus {
        let data = changes[kSecValueData as String] as? Data
        return stored.withLock {
            guard $0 != nil else { return errSecItemNotFound }
            $0 = data
            return errSecSuccess
        }
    }

    func read(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        stored.withLock { ($0 == nil ? errSecItemNotFound : errSecSuccess, $0) }
    }

    func delete(_ query: [String: Any]) -> OSStatus { errSecSuccess }
}

@Test func overlappingConfirmStillStores() throws {
    let pins = CertificatePins(keychain: OvertakenKeychain())
    let address = try ServerAddress(parsing: "192.168.1.10")

    try pins.confirm(plain, for: address)
    #expect(try pins.fingerprint(for: address) == plain)
}

@Test(arguments: ["", "AB:CD", "not a fingerprint"])
func onlyFingerprintsAreStored(_ text: String) throws {
    let keychain = FakeKeychain()
    let address = try ServerAddress(parsing: "192.168.1.10")

    #expect(throws: CertificatePinError.notAFingerprint) {
        try CertificatePins(keychain: keychain).confirm(text, for: address)
    }
    #expect(keychain.queries.isEmpty)
}

@Test func systemKeychainTakesThePin() throws {
    let pins = CertificatePins()
    let address = try ServerAddress(parsing: "pin-test.invalid")
    defer { try? pins.remove(for: address) }

    try pins.confirm(shown, for: address)
    try pins.confirm(other, for: address)
    #expect(try pins.fingerprint(for: address) == other)
    try pins.remove(for: address)
    #expect(try pins.fingerprint(for: address) == nil)
}
