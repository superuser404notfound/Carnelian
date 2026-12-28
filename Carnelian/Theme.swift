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
