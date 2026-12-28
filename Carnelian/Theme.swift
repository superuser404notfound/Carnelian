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
        self.init(verbatim: String(localized: resource))
    }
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
