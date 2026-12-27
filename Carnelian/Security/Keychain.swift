import Foundation
import Security

/// The keychain calls, so tests can check what is asked of it.
nonisolated protocol KeychainAccess: Sendable {
    func add(_ item: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], with changes: [String: Any]) -> OSStatus
    func read(_ query: [String: Any]) -> (status: OSStatus, data: Data?)
    /// Every match with the attributes and data the query asks for.
    func readAll(_ query: [String: Any]) -> (status: OSStatus, items: [[String: Any]])
    func delete(_ query: [String: Any]) -> OSStatus
}

nonisolated struct SystemKeychain: KeychainAccess {
    func add(_ item: [String: Any]) -> OSStatus {
        SecItemAdd(item as CFDictionary, nil)
    }

    func update(_ query: [String: Any], with changes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, changes as CFDictionary)
    }

    func read(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    func readAll(_ query: [String: Any]) -> (status: OSStatus, items: [[String: Any]]) {
        var result: CFTypeRef?
        let query = query.merging([kSecMatchLimit as String: kSecMatchLimitAll]) { $1 }
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? [[String: Any]] ?? [])
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}
