import Foundation
import NetBirdKit
import Testing

/// The certificate rules inside a real app, where App Transport Security has its say too.
///
/// Runs only against the disposable server from `Scripts/testserver/up.sh`. `xcodebuild` hands over variables
/// that start with `TEST_RUNNER_`, for example `TEST_RUNNER_CARNELIAN_TEST_URL`:
/// - `CARNELIAN_TEST_URL`, `CARNELIAN_TEST_TOKEN`: from `build/testserver/env`
/// - `CARNELIAN_TEST_FINGERPRINT`: `openssl x509 -in build/testserver/server.crt -noout -fingerprint -sha256`
/// - `CARNELIAN_TEST_TRUSTED=1`: only after `xcrun simctl keychain <device> add-root-cert build/testserver/server.crt`.
///   Erase the simulator afterwards, `keychain reset` left the certificate trusted.
private nonisolated enum TestServer {
    static func value(_ name: String) -> String? { ProcessInfo.processInfo.environment["CARNELIAN_TEST_\(name)"] }

    static let isAvailable = value("URL") != nil && value("TOKEN") != nil && value("FINGERPRINT") != nil
    static let isTrusted = value("TRUSTED") == "1"
    static let wrongPin = Array(repeating: "AB", count: 32).joined(separator: ":")

    static func fingerprint() throws -> String { try #require(value("FINGERPRINT")) }
    static func address() throws -> ServerAddress { try ServerAddress(parsing: try #require(value("URL"))) }

    static func client(pin: String?, at address: ServerAddress? = nil) throws -> APIClient {
        let address = try address ?? self.address()
        return APIClient(
            address: address,
            credential: Credential.token(try #require(value("TOKEN"))),
            isReadOnly: true,
            transport: URLSessionTransport(address: address, pinnedFingerprint: pin)
        )
    }

    static func failure(_ client: APIClient) async -> APIError? {
        do {
            _ = try await client.get("/api/peers")
            return nil
        } catch {
            return error
        }
    }
}

@Suite(.enabled(if: TestServer.isAvailable, "They need the disposable server and its values, see the top of this file."), .timeLimit(.minutes(1)))
struct TestServerTests {
    @Test func showsItsCertificate() async throws {
        let summary = try await presentedCertificate(at: try TestServer.address())

        #expect(summary.sha256 == (try TestServer.fingerprint()))
        #expect(summary.subject == "Carnelian test server")
        #expect(summary.issuer == "Carnelian test server")
        #expect(summary.validUntil != nil)
    }

    @Test func pinnedWorks() async throws {
        #expect(await TestServer.failure(try TestServer.client(pin: try TestServer.fingerprint())) == nil)
    }

    @Test(.enabled(if: !TestServer.isTrusted, "Only without CARNELIAN_TEST_TRUSTED=1.")) func unpinnedIsRejected() async throws {
        #expect(await TestServer.failure(try TestServer.client(pin: nil)) == .certificateRejected)
    }

    @Test(.enabled(if: !TestServer.isTrusted, "Only without CARNELIAN_TEST_TRUSTED=1.")) func wrongPinSaysChanged() async throws {
        let client = try TestServer.client(pin: TestServer.wrongPin)
        let expected = APIError.certificateChanged(old: TestServer.wrongPin, new: try TestServer.fingerprint())

        // This server speaks HTTP/2, where all of them wait for the same connection.
        await withTaskGroup(of: APIError?.self) { group in
            for _ in 0..<8 { group.addTask { await TestServer.failure(client) } }
            for await error in group { #expect(error == expected) }
        }
    }

    @Test(.enabled(if: TestServer.isTrusted, "Only with CARNELIAN_TEST_TRUSTED=1.")) func trustedNeedsNoPin() async throws {
        #expect(await TestServer.failure(try TestServer.client(pin: nil)) == nil)
    }

    @Test(.enabled(if: TestServer.isTrusted, "Only with CARNELIAN_TEST_TRUSTED=1.")) func trustedDoesNotPassAnotherPin() async throws {
        let expected = APIError.certificateChanged(old: TestServer.wrongPin, new: try TestServer.fingerprint())
        #expect(await TestServer.failure(try TestServer.client(pin: TestServer.wrongPin)) == expected)
        #expect(await TestServer.failure(try TestServer.client(pin: try TestServer.fingerprint())) == nil)
    }
}
