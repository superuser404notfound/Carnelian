import Foundation
import NetBirdKit
import Synchronization
import Testing

/// In the app, because only there is a version to read.
@Test func requestsNameTheAppAndItsVersion() async throws {
    nonisolated final class Listener: HTTPTransport {
        let userAgent = Mutex<String?>(nil)
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            userAgent.withLock { $0 = request.value(forHTTPHeaderField: "User-Agent") }
            throw URLError(.cannotConnectToHost)
        }
    }
    let listener = Listener()
    let client = APIClient(
        address: try ServerAddress(parsing: "nas.local"), credential: Credential.token("abc"), isReadOnly: true, transport: listener
    )
    _ = try? await client.get("/api/peers")

    let version = try #require(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
    #expect(version.contains(/^[0-9]+\.[0-9]/))
    #expect(listener.userAgent.withLock { $0 } == "Carnelian/\(version)")
}
