import Foundation
import NetBirdKit
import Security

/// Where the dashboard of a server is, if it has an address of its own. One item per server address, on this device only.
///
/// Invite links lead there, with a token in them. So it goes with its server: another server address starts without one.
nonisolated struct DashboardAddresses {
    private let keychain: any KeychainAccess

    init(keychain: any KeychainAccess = SystemKeychain()) {
        self.keychain = keychain
    }

    /// The address of the server unless the user gave another one. Throws if the device does not say, because a link to a
    /// wrong address would hand the token to somebody else.
    func address(for server: ServerAddress) throws(CertificatePinError) -> ServerAddress {
        let one = [kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne] as [String: Any]
        let (status, data) = keychain.read(query(for: server).merging(one) { $1 })
        if status == errSecItemNotFound { return server }
        guard status == errSecSuccess else { throw .keychain(status) }
        guard let data, let address = try? ServerAddress(parsing: String(decoding: data, as: UTF8.self)) else { throw .keychain(errSecDecode) }
        return address
    }

    func set(_ dashboard: ServerAddress, for server: ServerAddress) throws(CertificatePinError) {
        guard dashboard != server else { return try remove(for: server) }
        let data = [kSecValueData as String: Data(dashboard.origin.utf8)]
        var status = keychain.update(query(for: server), with: data)
        if status == errSecItemNotFound {
            let access = [kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
            status = keychain.add(query(for: server).merging(data) { $1 }.merging(access) { $1 })
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    func remove(for server: ServerAddress) throws(CertificatePinError) {
        let status = keychain.delete(query(for: server))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
    }

    private func query(for server: ServerAddress) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "de.superuser404.Carnelian.dashboards",
            kSecAttrAccount as String: server.origin,
            kSecAttrSynchronizable as String: false,
        ]
    }
}

/// The dashboard of one server.
struct Dashboard {
    let server: ServerAddress
    let addresses: DashboardAddresses

    /// Nil if the device does not say.
    var address: ServerAddress? { try? addresses.address(for: server) }

    func set(_ address: ServerAddress) throws(CertificatePinError) { try addresses.set(address, for: server) }
}
