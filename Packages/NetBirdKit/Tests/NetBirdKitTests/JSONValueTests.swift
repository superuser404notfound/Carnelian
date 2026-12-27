import Foundation
import NetBirdKit
import Testing

private func json(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

@Test func jsonRoundTripKeepsLargeIntegersAndUnknownFields() throws {
    let original = try json(#"{"id":"a","big":9007199254740993,"x":{"y":[1,2.5,null]},"on":true,"one":1}"#)
    let encoded = try JSONEncoder().encode(original)

    #expect(original["big"] == .int(9_007_199_254_740_993))
    #expect(original["x"]?["y"] == .array([.int(1), .double(2.5), .null]))
    #expect(original["on"] == .bool(true))
    #expect(original["one"] == .int(1))
    #expect(String(decoding: encoded, as: UTF8.self).contains("9007199254740993"))
    #expect(try JSONDecoder().decode(JSONValue.self, from: encoded) == original)
}

@Test func subscriptOnAnythingButAnObjectIsNil() throws {
    #expect(try json("[1]")["x"] == nil)
    #expect(try json(#""x""#)["x"] == nil)
    #expect(try json("{}")["x"] == nil)
}

// 512 levels is the most JSONDecoder takes, and enough to overflow a background thread's stack.
@Test(arguments: [("[", "]"), (#"{"a":"#, "}")])
func deeplyNestedJSONIsRefused(_ open: String, _ close: String) throws {
    func nested(_ depth: Int) -> String {
        String(repeating: open, count: depth) + "1" + String(repeating: close, count: depth)
    }
    _ = try json(nested(100))
    for depth in [200, 512, 100_000] {
        #expect(throws: DecodingError.self) { try json(nested(depth)) }
    }
}
