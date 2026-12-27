import Foundation
import Security

/// The four keychain calls, so tests can check what is asked of it.
nonisolated protocol KeychainAccess: Sendable {
    func add(_ item: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], with changes: [String: Any]) -> OSStatus
    func read(_ query: [String: Any]) -> (status: OSStatus, data: Data?)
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

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}
