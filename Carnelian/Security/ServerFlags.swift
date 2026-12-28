import Foundation
import NetBirdKit
import Security
import Synchronization

/// A switch per server on this device. One item per address without any content, and no item means off.
///
/// In the keychain like the certificates: UserDefaults go when the app is deleted, which would silently allow changes
/// again, and they are a plain file that must not hold addresses.
nonisolated final class ServerFlags: Sendable {
    enum Kind: String {
        /// The servers this device may only look at.
        case readOnly = "read-only-servers"
        /// An access token of the app may still exist there, and the user has not confirmed reading that yet.
        case oldToken = "old-tokens"
    }

    private let kind: Kind
    private let keychain: any KeychainAccess
    /// In memory too, because a change with several steps has to finish after the device was locked.
    private let known = Mutex<[ServerAddress: Bool]>([:])

    init(_ kind: Kind, keychain: any KeychainAccess = SystemKeychain()) {
        self.kind = kind
        self.keychain = keychain
    }

    /// If the keychain does not say, the server is read-only.
    func isOn(for address: ServerAddress) -> Bool {
        known.withLock { known in
            if let isOn = known[address] { return isOn }
            switch keychain.read(query(for: address)).status {
            case errSecSuccess: known[address] = true
            case errSecItemNotFound: known[address] = false
            default: return kind == .readOnly
            }
            return known[address] == true
        }
    }

    func set(_ isOn: Bool, for address: ServerAddress) throws(CertificatePinError) {
        let status = known.withLock { known in
            var status = isOn
                ? keychain.add(query(for: address).merging([
                    kSecValueData as String: Data(),
                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                ]) { $1 })
                : keychain.delete(query(for: address))
            if status == (isOn ? errSecDuplicateItem : errSecItemNotFound) { status = errSecSuccess }
            if status == errSecSuccess { known[address] = isOn }
            return status
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    private func query(for address: ServerAddress) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "de.superuser404.Carnelian.\(kind.rawValue)",
            kSecAttrAccount as String: address.origin,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
