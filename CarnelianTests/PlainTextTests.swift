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

    /// The hyphen would look like a part of the name.
    @Test func aNameIsNeverHyphenated() throws {
        func pixels(_ text: Text) throws -> Data {
            let view = text.font(.body).dynamicTypeSize(.accessibility5).foregroundStyle(.black).frame(width: 314, alignment: .leading)
                // iOS hyphenates this name in German, but not in English.
                .typesettingLanguage(Locale.Language(identifier: "de"))
            return try #require(ImageRenderer(content: view).uiImage?.pngData())
        }
        let name = "peer-one.netbird.selfhosted"
        let lines = "peer-one.\nnetbird.\nselfhosted"
        #expect(try pixels(Text(verbatim: name.withBreakPoints)) != pixels(Text(verbatim: lines)))
        #expect(try pixels(Text(name: name)) == pixels(Text(verbatim: lines)))
        let resource: LocalizedStringResource = "\(name.withBreakPoints) everything"
        #expect(try pixels(Text(plain: resource)) == pixels(Text(verbatim: lines + "\neverything")))
    }

    /// Without this the test above could pass because the two renders never differ.
    @Test func formattingWouldBeSeen() throws {
        #expect(try pixels(Text(LocalizedStringKey("Delete **x**?"))) != pixels(Text(verbatim: "Delete **x**?")))
    }
}
