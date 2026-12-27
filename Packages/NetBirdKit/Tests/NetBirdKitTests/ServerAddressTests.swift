import Foundation
import NetBirdKit
import Testing

@Test(arguments: [
    "netbird.example.com", " https://NetBird.example.com/ ", "https://netbird.example.com/api",
    "netbird.example.com:443", "https://netbird.example.com/api/", "HTTPS://netbird.example.com",
])
func sameServer(_ input: String) throws {
    #expect(try ServerAddress(parsing: input).origin == "https://netbird.example.com")
}

@Test func keepsPort() throws {
    let address = try ServerAddress(parsing: "nb.example.com:8443")
    #expect(address.origin == "https://nb.example.com:8443")
    #expect(address.host == "nb.example.com")
    #expect(address.port == 8443)
}

@Test func readsIPv6Literal() throws {
    let address = try ServerAddress(parsing: "https://[FD00::1]:8443")
    #expect(address.host == "fd00::1")
    #expect(address.port == 8443)
    #expect(address.origin == "https://[fd00::1]:8443")
    #expect(address.url(path: "/api/peers").absoluteString == "https://[fd00::1]:8443/api/peers")
    #expect(try ServerAddress(parsing: "[fd00::1]").origin == "https://[fd00::1]")
}

@Test func dropsTrailingDot() throws {
    #expect(try ServerAddress(parsing: "https://nb.example.com./").origin == "https://nb.example.com")
}

@Test func writesInternationalNamesAsPunycode() throws {
    #expect(try ServerAddress(parsing: "müller.example").host == "xn--mller-kva.example")
}

@Test func buildsURLs() throws {
    let address = try ServerAddress(parsing: "nb.example.com")
    #expect(address.url(path: "/api/peers").absoluteString == "https://nb.example.com/api/peers")
    #expect(address.url(path: "api/peers").absoluteString == "https://nb.example.com/api/peers")
    #expect(address.url(path: "/api/peers/a b?c").absoluteString == "https://nb.example.com/api/peers/a%20b%3Fc")
}

@Test func refusesHTTP() {
    #expect(throws: AddressError.notHTTPS) { try ServerAddress(parsing: "http://nb.example.com") }
}

@Test(arguments: ["", "  \n "])
func refusesEmpty(_ input: String) {
    #expect(throws: AddressError.empty) { try ServerAddress(parsing: input) }
}

@Test(arguments: [
    "https://user:pw@nb.example.com", "https://nb.example.com/other", "ftp://nb.example.com",
    "user:pw@nb.example.com", "https://@nb.example.com", "https://", "https://:443",
    "nb.example.com:0", "nb.example.com:99999", "nb.example.com:abc", "nb example.com",
    "https://a%20b", "https://nb.example.com?token=x", "https://nb.example.com/#x",
    "https://[zz]", "https://[fe80::1%25en0]", "nb..example.com", ".",
])
func refusesOdd(_ input: String) {
    #expect(throws: AddressError.invalid) { try ServerAddress(parsing: input) }
}

@Test func errorNeverRepeatsTheLogin() {
    for input in ["https://admin:hunter2@nb.example.com", "http://admin:hunter2@nb.example.com"] {
        let error = #expect(throws: AddressError.self) { try ServerAddress(parsing: input) }
        let text = "\(String(describing: error)) \(String(reflecting: error)) \(error?.localizedDescription ?? "")"
        #expect(!text.contains("hunter2"))
        #expect(!text.contains("admin"))
    }
}

@Test func survivesCodingAndChecksStoredValues() throws {
    let address = try ServerAddress(parsing: "[fd00::1]:8443")
    let data = try JSONEncoder().encode(address)
    #expect(try JSONDecoder().decode(ServerAddress.self, from: data) == address)

    for stored in [#"{"host":"a@b","port":443}"#, #"{"host":"nb.example.com/x","port":443}"#, #"{"host":"nb.example.com","port":0}"#] {
        #expect(throws: (any Error).self) { try JSONDecoder().decode(ServerAddress.self, from: Data(stored.utf8)) }
    }
}

@Test(arguments: ["nb.example.com:18446744073709551616", "https://[fd00::1]:18446744073709551616", "nb.example.com:65536", "nb.example.com:0"])
func refusesPortOutOfRange(_ input: String) {
    #expect(throws: AddressError.invalid) { try ServerAddress(parsing: input) }
}

@Test(arguments: ["http:", "http:/api", "HTTP:nb.example.com"])
func schemeWithoutSlashesIsStillHTTP(_ input: String) {
    #expect(throws: AddressError.notHTTPS) { try ServerAddress(parsing: input) }
}

@Test(arguments: ["https:", "https:/api", "https:nb.example.com"])
func httpsWithoutSlashesIsNotAHost(_ input: String) {
    #expect(throws: AddressError.invalid) { try ServerAddress(parsing: input) }
}

@Test func spellingsOfOneIPv6AddressAreOneServer() throws {
    let long = try ServerAddress(parsing: "[FD00:0:0::1]")
    let short = try ServerAddress(parsing: "[fd00::1]")
    #expect(long == short)
    #expect(long.host == "fd00::1")
}

@Test(arguments: [
    ("192.168.1.10:8443", true), ("127.0.0.1", true), ("[fd00::1]", true), ("[::1]:8443", true),
    ("localhost", true), ("LOCALHOST.", true), ("nas.local", true), ("nas.home.local.", true),
    ("nb.example.com", false), ("nas", true), ("2130706433", false), ("nas.lan", false), ("nas.notlocal", false),
    ("nas.local.example.com", false), ("127.0.0.1.example.com", false), ("localhost.example.com", false),
    ("1.2.3", false), ("256.1.1.1", false),
    ("126.255.255.255", false), ("127.255.255.255", true), ("128.0.0.0", false),
    ("9.255.255.255", false), ("10.0.0.0", true), ("10.255.255.255", true), ("11.0.0.0", false),
    ("172.15.255.255", false), ("172.16.0.1", true), ("172.31.255.255", true), ("172.32.0.0", false),
    ("192.167.255.255", false), ("192.168.0.0", true), ("192.168.255.255", true), ("192.169.0.0", false),
    ("100.64.0.1", false), ("100.127.255.255", false), ("169.254.1.1", false), ("8.8.8.8", false), ("0.0.0.0", false),
    ("[fbff::1]", false), ("[fc00::1]", true), ("[fdff::1]", true), ("[fe00::1]", false), ("[fe80::1]", false),
    ("[::]", false), ("[::2]", false), ("[1::1]", false), ("[2001:db8::1]", false),
    ("[::ffff:10.0.0.1]", true), ("[::ffff:127.0.0.1]", true), ("[::ffff:100.64.0.1]", false), ("[::ffff:8.8.8.8]", false),
    ("[::fffe:10.0.0.1]", false), ("[::10.0.0.1]", false),
    ("0x08080808", false), ("0X7F000001", false), ("0x123456789abcdef01", false), ("017700000001", false),
    ("127.1", false), ("0x7f.1", false), ("0x7f.0.0.1", false), ("0177.0.0.1", false), ("010.0.0.1", false), ("10.1", false),
    ("0xnas", true), ("cafe", true),
])
func fingerprintConfirmationWorksOnlyWhereTheSystemAllowsIt(_ input: String, _ allowed: Bool) throws {
    #expect(try ServerAddress(parsing: input).allowsFingerprintConfirmation == allowed)
}
