import Foundation
import LocalAuthentication
import NetBirdKit
import Security
import Testing
@testable import Carnelian

private let first = StoredLogin(secret: "nbp_first", tokenID: "t1", expiresAt: Date(timeIntervalSince1970: 1_800_000_000))
private let second = StoredLogin(secret: "nbp_second", tokenID: nil, expiresAt: nil)

private func address(_ text: String = "nb.example.com") throws -> ServerAddress { try ServerAddress(parsing: text) }

private func protection(_ flags: SecAccessControlCreateFlags = .userPresence) throws -> SecAccessControl {
    try #require(SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, flags, nil))
}

@Test func loginIsBoundToTheDevice() async throws {
    let keychain = FakeKeychain()
    let store = CredentialStore(keychain: keychain)
    try store.save(first, for: address())
    try store.save(second, for: address())
    try store.save(first, for: address())
    _ = try await store.load(for: address(), context: LAContext())
    try store.delete(for: address())

    let adds = keychain.calls.filter { $0.call == .add }.map(\.query)
    #expect(adds.count >= 3)
    // Otherwise the comparison below would pass for any access control.
    #expect(try !CFEqual(protection(), protection(.devicePasscode)))
    for item in adds {
        let access = try #require(item[kSecAttrAccessControl as String])
        #expect(CFEqual(access as CFTypeRef, try protection()))
        #expect(item[kSecAttrAccessible as String] == nil)
    }
    #expect(!keychain.calls.isEmpty)
    for query in keychain.calls.map(\.query) {
        #expect(query[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(query[kSecAttrAccount as String] as? String == "https://nb.example.com")
    }
}

@Test func loginComesBack() async throws {
    let store = CredentialStore(keychain: FakeKeychain())
    #expect(try await store.load(for: address(), context: LAContext()) == nil)
    try store.save(first, for: address())
    #expect(try await store.load(for: address(), context: LAContext()) == first)
}

@Test func loginBelongsToOneOrigin() async throws {
    let store = CredentialStore(keychain: FakeKeychain())
    try store.save(first, for: address())
    #expect(try await store.load(for: address("nb.example.com:8443"), context: LAContext()) == nil)
    #expect(try await store.load(for: address("other.example.com"), context: LAContext()) == nil)
    try store.delete(for: address("nb.example.com:8443"))
    #expect(try await store.load(for: address("https://NB.example.com/api"), context: LAContext()) == first)
}

@Test(arguments: [errSecAuthFailed, errSecNotAvailable, errSecParam])
func noPasscodeIsExplained(_ status: OSStatus) throws {
    let keychain = FakeKeychain()
    keychain.fail { call, _ in call == .add ? status : nil }

    #expect(throws: CredentialError.noPasscode) {
        try CredentialStore(keychain: keychain, hasPasscode: { false }).save(first, for: address())
    }
    #expect(throws: CredentialError.failed(status)) {
        try CredentialStore(keychain: keychain, hasPasscode: { true }).save(first, for: address())
    }
    #expect(keychain.items.isEmpty)
}

@Test func replacingAsksNobodyAndLeavesOneLogin() async throws {
    let keychain = FakeKeychain()
    let store = CredentialStore(keychain: keychain)
    for login in [first, second, first, second] {
        try store.save(login, for: address())
        #expect(keychain.items.count == 1)
        #expect(keychain.prompts == 0)
        #expect(try await store.load(for: address(), context: LAContext()) == login)
        #expect(keychain.prompts == 1)
        keychain.resetPrompts()
    }
}

/// Fails every single step of a replacement in turn, from both starting positions.
@Test(arguments: [0, 1], [FakeKeychain.Call.add, .delete])
func failedReplacementKeepsALogin(savesBefore: Int, broken: FakeKeychain.Call) async throws {
    for step in 0..<3 {
        let keychain = FakeKeychain()
        let store = CredentialStore(keychain: keychain)
        for _ in 0..<(savesBefore + 1) { try store.save(first, for: address()) }

        nonisolated(unsafe) var seen = 0
        keychain.fail { call, _ in
            guard call == broken else { return nil }
            defer { seen += 1 }
            return seen == step ? errSecIO : nil
        }
        let saved = (try? store.save(second, for: address())) != nil
        keychain.work()

        #expect(try await store.load(for: address(), context: LAContext()) == (saved ? second : first))
        // Whatever was left behind, the next save and a sign-out clean up.
        try store.save(second, for: address())
        #expect(try await store.load(for: address(), context: LAContext()) == second)
        #expect(keychain.items.count == 1)
        try store.delete(for: address())
        #expect(keychain.items.isEmpty)
    }
}

/// A replacement was stopped halfway and left both logins behind.
@Test func signOutNeverBringsBackAnOlderLogin() async throws {
    let keychain = FakeKeychain()
    let store = CredentialStore(keychain: keychain)
    try store.save(first, for: address())
    try store.save(first, for: address())
    keychain.fail { call, _ in call == .delete ? errSecIO : nil }
    try store.save(second, for: address())
    #expect(keychain.items.count == 2)

    for broken in 0..<2 {
        nonisolated(unsafe) var seen = 0
        keychain.fail { call, _ in
            guard call == .delete else { return nil }
            defer { seen += 1 }
            return seen == broken ? errSecIO : nil
        }
        #expect(throws: CredentialError.failed(errSecIO)) { try store.delete(for: address()) }
        keychain.work()
        #expect(try await store.load(for: address(), context: LAContext()) == second)
    }
    try store.delete(for: address())
    #expect(keychain.items.isEmpty)
    try store.delete(for: address())
}

@Test func loadUsesTheContextOffTheMainThread() async throws {
    let keychain = FakeKeychain()
    let store = CredentialStore(keychain: keychain)
    let context = LAContext()
    #expect(try await store.load(for: address(), context: context) == nil)

    #expect(!keychain.calls.isEmpty)
    #expect(!keychain.wasUsedOnMainThread)
    for query in keychain.calls.map(\.query) {
        #expect(query[kSecUseAuthenticationContext as String] as? LAContext === context)
    }
}

@Test func cancelledIsNotAMissingLogin() async throws {
    let keychain = FakeKeychain(failure: errSecUserCanceled)
    await #expect(throws: CredentialError.cancelled) {
        try await CredentialStore(keychain: keychain).load(for: address(), context: LAContext())
    }
    // One question is enough, the second place is not tried.
    #expect(keychain.calls.count == 1)
}

@Test func promptTakenAwayIsCancelled() async throws {
    let store = CredentialStore(keychain: FakeKeychain(failure: errSecAuthFailed), hasPasscode: { true })
    await #expect(throws: CredentialError.cancelled) { try await store.load(for: address(), context: LAContext()) }
}

@Test func cancelledTaskEndsThePrompt() async throws {
    let keychain = FakeKeychain()
    let store = CredentialStore(keychain: keychain, hasPasscode: { true })
    try store.save(first, for: address())
    keychain.fail { call, query in
        guard call == .read, let context = query[kSecUseAuthenticationContext as String] as? LAContext else { return nil }
        // Stands in for the Face ID sheet: it stays until the context becomes invalid.
        let deadline = Date.now.addingTimeInterval(10)
        while Date.now < deadline {
            var error: NSError?
            if !context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error), error?.code == LAError.invalidContext.rawValue {
                return errSecAuthFailed
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return errSecIO
    }
    let target = try address()
    let task = Task { () -> CredentialError? in
        do throws(CredentialError) {
            _ = try await store.load(for: target, context: LAContext())
            return nil
        } catch { return error }
    }
    try await Task.sleep(for: .milliseconds(50))
    task.cancel()
    #expect(await task.value == .cancelled)
}

@Test func lockedKeychainIsNotAMissingLogin() async throws {
    let store = CredentialStore(keychain: FakeKeychain(failure: errSecInteractionNotAllowed), hasPasscode: { true })
    await #expect(throws: CredentialError.failed(errSecInteractionNotAllowed)) {
        try await store.load(for: address(), context: LAContext())
    }
    #expect(throws: CredentialError.failed(errSecInteractionNotAllowed)) { try store.delete(for: address()) }
}

@Test(arguments: [errSecAuthFailed, errSecNotAvailable, errSecDecode, errSecInteractionNotAllowed])
func removedPasscodeMeansNoLogin(_ status: OSStatus) async throws {
    let store = CredentialStore(keychain: FakeKeychain(failure: status), hasPasscode: { false })
    #expect(try await store.load(for: address(), context: LAContext()) == nil)
}

@Test func damagedLoginMeansSigningInAgain() async throws {
    let keychain = FakeKeychain()
    let store = CredentialStore(keychain: keychain)
    try store.save(first, for: address())
    keychain.replaceData(with: Data("nbp_first".utf8))
    #expect(try await store.load(for: address(), context: LAContext()) == nil)
    try store.save(second, for: address())
    #expect(try await store.load(for: address(), context: LAContext()) == second)
}

@Test func loginIsNeverPrinted() {
    struct Holder { let login: StoredLogin; let maybe: StoredLogin?; let list: [StoredLogin] }
    let holder = Holder(login: first, maybe: first, list: [first])
    var dumped = ""
    dump(holder, to: &dumped)
    dump(first, to: &dumped)
    let texts = ["\(first)", String(reflecting: first), "\(holder)", String(reflecting: holder), dumped, "\(Mirror(reflecting: first).children.map { $0 })"]
    for text in texts {
        #expect(!text.contains("nbp_"))
        #expect(!text.contains("t1"))
    }
}

/// The real keychain. The iOS 27.2 simulator stores the item but hands it out without asking, so this shows
/// that iOS takes the calls, not that it protects the login.
@Suite(.serialized) struct SystemLoginTests {
    @Test func systemKeychainKeepsALogin() async throws {
        let store = CredentialStore()
        let target = try address("login-test.invalid")
        defer { try? store.delete(for: target) }

        do throws(CredentialError) {
            try store.save(first, for: target)
        } catch .noPasscode {
            #expect(try await store.load(for: target, context: LAContext()) == nil)
            return
        }
        try store.save(second, for: target)
        // Fails instead of waiting for a face where the item really is protected.
        let context = LAContext()
        context.interactionNotAllowed = true
        do throws(CredentialError) {
            #expect(try await store.load(for: target, context: context) == second)
        } catch {
            #expect(error == .failed(errSecInteractionNotAllowed))
        }
        try store.delete(for: target)
        #expect(try await store.load(for: target, context: LAContext()) == nil)
    }
}
