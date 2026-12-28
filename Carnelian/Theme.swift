import SwiftUI

enum Theme {
    static let background = Color(.canvas)
    static let card = Color(.surface)
    static let ink = Color(.ink)
    static let secondaryInk = Color(.inkMuted)
    static let separator = Color(.hairline)
    static let accent = Color(.accent)
    static let soft = Color(.soft)
    /// Text on an accent fill. White would be unreadable on the light accent of dark mode.
    static let onAccent = Color(.onAccent)
    static let online = Color(.online)

    static let cardRadius: CGFloat = 18
}

extension Text {
    /// A resource with every argument taken literally. `Text(resource)` reads Markdown and links in the
    /// arguments too, and names come from the server.
    init(plain resource: LocalizedStringResource) {
        let text = String(localized: resource)
        var styled = AttributedString(text)
        // Every address and name with a place to wrap in it.
        for word in text.ranges(of: /[^\s\x{200B}]*\x{200B}\S*/) {
            if let range = Range(word, in: styled) { styled[range].languageIdentifier = Self.noLanguage }
        }
        self.init(styled, spoken: text)
    }

    /// A name or an address, with places to wrap. VoiceOver reads the text without them.
    init(name: String) {
        let text = name.withBreakPoints
        var styled = AttributedString(text)
        styled.languageIdentifier = Self.noLanguage
        self.init(styled, spoken: text)
    }

    /// "No linguistic content". In any language iOS hyphenates a word that does not fit, and in a name that hyphen
    /// looks like a part of it.
    private static let noLanguage = "zxx"

    private init(_ styled: AttributedString, spoken text: String) {
        self = Text(styled).accessibilityLabel(Text(verbatim: text.replacing(String.breakPoint, with: "")))
    }
}

extension String {
    /// Lets a long address wrap after its dots, colons and slashes. Without them iOS cuts a word anywhere and adds a
    /// hyphen that is not part of the address.
    var withBreakPoints: String { replacing(/([.:\/@_-])(?=[^.:\/@_\-\s])/) { "\($0.1)\(Self.breakPoint)" } }
    fileprivate static let breakPoint = "\u{200B}"
}

/// The filled button in the accent colour.
struct FilledButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .multilineTextAlignment(.center)
            .foregroundStyle(Theme.onAccent)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background {
                // Darkening the fill alone keeps the label's contrast, fading the whole button would not.
                Theme.accent.overlay(Color.black.opacity(configuration.isPressed ? 0.15 : 0))
            }
            .clipShape(.rect(cornerRadius: Theme.cardRadius))
    }
}

/// The quiet button below a filled one.
struct PlainButton: View {
    let title: LocalizedStringResource
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: LocalizedStringResource, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(plain: title)
                .foregroundStyle(isEnabled ? Theme.accent : Theme.secondaryInk)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
