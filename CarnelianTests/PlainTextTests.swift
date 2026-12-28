import Foundation
import SwiftUI
import Testing
@testable import Carnelian

/// Titles and consequences carry names from the server, which must never turn into formatting or links.
@MainActor
struct PlainTextTests {
    nonisolated static let names = ["nas-basement", "**x**", "[a](https://example.com)", "_x_", "`x`", "~~x~~", "https://example.com"]

    private func pixels(_ text: Text) throws -> Data {
        let renderer = ImageRenderer(content: text.foregroundStyle(.black).padding().frame(width: 600))
        return try #require(renderer.uiImage?.pngData())
    }

    @Test(arguments: names)
    func aNameInATextStaysLiteral(_ name: String) throws {
        let resource: LocalizedStringResource = "Delete \(name)?"
        #expect(try pixels(Text(plain: resource)) == pixels(Text(verbatim: "Delete \(name)?")))
    }

    /// Without this the test above could pass because the two renders never differ.
    @Test func formattingWouldBeSeen() throws {
        #expect(try pixels(Text(LocalizedStringKey("Delete **x**?"))) != pixels(Text(verbatim: "Delete **x**?")))
    }
}
