import Foundation
import NetBirdKit
import Security

nonisolated enum CertificatePinError: Error, Equatable {
    case notAFingerprint
    case keychain(OSStatus)
}

/// The certificates the user confirmed, one per server address. They stay on this device.
nonisolated struct CertificatePins {
    private let keychain: any KeychainAccess

    init(keychain: any KeychainAccess = SystemKeychain()) {
        self.keychain = keychain
    }

    /// Throws if the keychain cannot be read. Taking that for "no pin yet" would ask the user to confirm
    /// a changed certificate as if it were the first one.
    func fingerprint(for address: ServerAddress) throws(CertificatePinError) -> String? {
        var query = query(for: address)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = keychain.read(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw .keychain(status) }
        guard let data, let pin = String(data: data, encoding: .utf8), Fingerprint.isComplete(pin) else {
            throw .notAFingerprint
        }
        return pin
    }

    /// Replaces an earlier pin for the same address.
    func confirm(_ fingerprint: String, for address: ServerAddress) throws(CertificatePinError) {
        guard Fingerprint.isComplete(fingerprint) else { throw .notAFingerprint }
        let values: [String: Any] = [
            kSecValueData as String: Data(Fingerprint.normal(fingerprint).utf8),
            // No Face ID here: a fingerprint is no secret, and it is needed before the login is.
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = keychain.update(query(for: address), with: values)
        if status == errSecItemNotFound {
            status = keychain.add(query(for: address).merging(values) { $1 })
        }
        // Another call added it in between.
        if status == errSecDuplicateItem {
            status = keychain.update(query(for: address), with: values)
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    func remove(for address: ServerAddress) throws(CertificatePinError) {
        let status = keychain.delete(query(for: address))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
    }

    private func query(for address: ServerAddress) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "de.superuser404.Carnelian.certificate-pins",
            kSecAttrAccount as String: address.origin,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
