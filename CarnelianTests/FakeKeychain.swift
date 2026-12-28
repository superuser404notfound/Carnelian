import Foundation
import LocalAuthentication
import Security
@testable import Carnelian

/// Behaves like the iOS keychain where it matters here: items are told apart by service, account and whether
/// they sync, and touching the data of a protected item asks the user once per LAContext.
nonisolated final class FakeKeychain: KeychainAccess, @unchecked Sendable {
    enum Call { case add, update, read, readAll, delete }

    private let lock = NSRecursiveLock()
    private var stored: [[String: Any]] = []
    private var log: [(call: Call, query: [String: Any])] = []
    private var askedFor: [LAContext] = []
    private var promptCount = 0
    private var ranOnMain = false
    private var rule: (Call, [String: Any]) -> OSStatus? = { _, _ in nil }

    init(failure: OSStatus? = nil) {
        if let failure { rule = { _, _ in failure } }
    }

    /// Return a status to make a call fail, nil to let it through.
    func fail(_ rule: @escaping (Call, [String: Any]) -> OSStatus?) { lock.withLock { self.rule = rule } }
    func work() { fail { _, _ in nil } }

    var items: [[String: Any]] { lock.withLock { stored } }
    var calls: [(call: Call, query: [String: Any])] { lock.withLock { log } }
    var queries: [[String: String]] { calls.map { $0.query.mapValues { "\($0)" } } }
    var prompts: Int { lock.withLock { promptCount } }
    var wasUsedOnMainThread: Bool { lock.withLock { ranOnMain } }

    func resetPrompts() { lock.withLock { promptCount = 0 } }
    func setItems(_ items: [[String: Any]]) { lock.withLock { stored = items } }
    func insert(_ item: [String: Any]) { lock.withLock { stored.append(item) } }
    func replaceData(with data: Data, account: String? = nil) {
        lock.withLock {
            for index in stored.indices where account == nil || Self.text(stored[index], kSecAttrAccount) == account {
                stored[index][kSecValueData as String] = data
            }
        }
    }

    private func note(_ call: Call, _ query: [String: Any]) -> OSStatus? {
        log.append((call, query))
        if Thread.isMainThread { ranOnMain = true }
        return rule(call, query)
    }

    private static func text(_ item: [String: Any], _ key: CFString) -> String? { item[key as String] as? String }
    private static func syncs(_ item: [String: Any]) -> Bool { item[kSecAttrSynchronizable as String] as? Bool ?? false }

    private func matches(_ query: [String: Any]) -> [Int] {
        let anySync = Self.text(query, kSecAttrSynchronizable) == kSecAttrSynchronizableAny as String
        return stored.indices.filter { index in
            let item = stored[index]
            return Self.text(item, kSecAttrService) == Self.text(query, kSecAttrService)
                && (query[kSecAttrAccount as String] == nil || Self.text(item, kSecAttrAccount) == Self.text(query, kSecAttrAccount))
                && (anySync || Self.syncs(item) == Self.syncs(query))
        }
    }

    private func ask(_ item: [String: Any], _ query: [String: Any]) {
        guard item[kSecAttrAccessControl as String] != nil else { return }
        let context = query[kSecUseAuthenticationContext as String] as? LAContext
        if let context, askedFor.contains(where: { $0 === context }) { return }
        if let context { askedFor.append(context) }
        promptCount += 1
    }

    func add(_ item: [String: Any]) -> OSStatus {
        lock.withLock {
            if let status = note(.add, item) { return status }
            guard matches(item).isEmpty else { return errSecDuplicateItem }
            stored.append(item)
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], with changes: [String: Any]) -> OSStatus {
        lock.withLock {
            if let status = note(.update, query.merging(changes) { $1 }) { return status }
            let found = matches(query)
            for index in found {
                ask(stored[index], query)
                stored[index].merge(changes) { $1 }
            }
            return found.isEmpty ? errSecItemNotFound : errSecSuccess
        }
    }

    func read(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        lock.withLock {
            if let status = note(.read, query) { return (status, nil) }
            guard let index = matches(query).first else { return (errSecItemNotFound, nil) }
            ask(stored[index], query)
            return (errSecSuccess, stored[index][kSecValueData as String] as? Data)
        }
    }

    func readAll(_ query: [String: Any]) -> (status: OSStatus, items: [[String: Any]]) {
        lock.withLock {
            if let status = note(.readAll, query) { return (status, []) }
            let found = matches(query).map { stored[$0] }
            return (found.isEmpty ? errSecItemNotFound : errSecSuccess, found)
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            if let status = note(.delete, query) { return status }
            let found = matches(query)
            for index in found.reversed() { stored.remove(at: index) }
            return found.isEmpty ? errSecItemNotFound : errSecSuccess
        }
    }
}
