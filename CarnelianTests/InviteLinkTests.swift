import Foundation
import NetBirdKit
import Security
import Testing
@testable import Carnelian

@Suite(.timeLimit(.minutes(1)))
struct InviteLinkTests {
    private let home = try! ServerAddress(parsing: "nb.example.com")
    private let other = try! ServerAddress(parsing: "https://dash.example.com:8443")

    @Test func theLinkEscapesTheToken() throws {
        let plain = InviteLink.url(token: Secret("nbi_aB3-x"), dashboard: home)
        #expect(plain.absoluteString == "https://nb.example.com/invite?token=nbi_aB3-x")
        let odd = InviteLink.url(token: Secret("a+b/c=&d#e %f?g"), dashboard: home)
        #expect(odd.absoluteString == "https://nb.example.com/invite?token=a%2Bb%2Fc%3D%26d%23e%20%25f%3Fg")
        #expect(URLComponents(url: odd, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "token", value: "a+b/c=&d#e %f?g")])
    }

    @Test func anotherDashboardAddressCounts() throws {
        let keychain = FakeKeychain()
        let dashboard = Dashboard(server: home, addresses: DashboardAddresses(keychain: keychain))
        #expect(dashboard.address == home)
        let input = DashboardInput(dashboard)
        #expect(input.text == home.origin)
        input.text = "dash.example.com:8443"
        #expect(input.store() == other)
        #expect(dashboard.address == other)
        #expect(DashboardInput(dashboard).text == other.origin)
        #expect(InviteLink.url(token: Secret("t"), dashboard: try #require(dashboard.address)).absoluteString == "https://dash.example.com:8443/invite?token=t")

        let item = try #require(keychain.items.first)
        #expect(item[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        // Another server knows nothing of it, and the own address needs no item.
        #expect(try DashboardAddresses(keychain: keychain).address(for: other) == other)
        input.text = home.origin
        #expect(input.store() == home)
        #expect(keychain.items.isEmpty)
    }

    @Test(arguments: [("http://dash.example.com", AddressError.notHTTPS), ("", .empty), ("dash example", .invalid)])
    func theDashboardAddressHasToBeHTTPS(_ text: String, _ problem: AddressError) {
        let keychain = FakeKeychain()
        let input = DashboardInput(Dashboard(server: home, addresses: DashboardAddresses(keychain: keychain)))
        input.text = text
        #expect(input.problem == problem)
        #expect(input.store() == nil)
        #expect(keychain.items.isEmpty)
    }

    /// People copy it from the browser, on whatever page they are.
    @Test(arguments: [
        ("https://dash.example.com/peers", "https://dash.example.com"), ("dash.example.com:8443/peers?tab=1#x", "https://dash.example.com:8443"),
        ("https://dash.example.com?a=b", "https://dash.example.com"),
    ]) func aLongerAddressSaysWhatIsEnough(_ typed: String, _ enough: String) {
        let input = DashboardInput(Dashboard(server: home, addresses: DashboardAddresses(keychain: FakeKeychain())))
        input.text = typed
        #expect(input.address == nil)
        #expect(input.hint.map { text($0) } == "Only the part up to the host and port is wanted, so \(enough) is enough.")
    }

    @Test(arguments: ["dash example", "https://user:word@dash.example.com/peers", "https:///peers", "https://dash example/peers"]) func whatIsNoAddressSaysSo(_ typed: String) {
        let input = DashboardInput(Dashboard(server: home, addresses: DashboardAddresses(keychain: FakeKeychain())))
        input.text = typed
        #expect(input.hint.map { text($0) } == "This is not an address.")
    }

    /// A guess would hand the token to somebody else.
    @Test func anUnreadableAddressIsNotGuessed() throws {
        let keychain = FakeKeychain()
        let addresses = DashboardAddresses(keychain: keychain)
        try addresses.set(other, for: home)
        keychain.replaceData(with: Data("http://dash.example.com".utf8))
        #expect(throws: CertificatePinError.self) { try addresses.address(for: home) }
        keychain.fail { call, _ in call == .read || call == .update ? errSecInteractionNotAllowed : nil }
        let input = DashboardInput(Dashboard(server: home, addresses: addresses))
        #expect(input.text.isEmpty)
        input.text = "dash.example.com"
        #expect(input.store() == nil)
        #expect(input.isNotStored)
    }
}
