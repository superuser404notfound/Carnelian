import SwiftUI

enum StatusTone {
    case positive, neutral, attention

    var color: Color {
        switch self {
        case .positive: Theme.online
        case .neutral: Theme.secondaryInk
        case .attention: Theme.accent
        }
    }
}

/// A status as symbol and text, so it never rests on colour alone.
struct StatusLabel: View {
    private let text: LocalizedStringResource
    private let symbol: String
    private let tone: StatusTone
    // Grows with the text. The symbol does too, and its badge reaches beyond its own width.
    @ScaledMetric(relativeTo: .subheadline) private var gap = 8

    init(_ text: LocalizedStringResource, symbol: String, tone: StatusTone) {
        self.text = text
        self.symbol = symbol
        self.tone = tone
    }

    // Toolbars and some lists show only the icon of a `Label`, so this is a plain stack.
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: gap) {
            Image(systemName: symbol)
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(plain: text)
        }
        .font(.subheadline)
        .foregroundStyle(tone.color)
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
extension LocalizedStringResource {
    /// Text for previews. A literal would end up in the string catalog.
    static func previewSample(_ text: String) -> Self {
        Self(stringLiteral: text)
    }
}

private struct StatusLabelSample: View {
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                StatusLabel(.previewSample("Online"), symbol: "circle.fill", tone: .positive)
                StatusLabel(.previewSample("2 h ago"), symbol: "circle", tone: .neutral)
                StatusLabel(.previewSample("Login expired"), symbol: "exclamationmark.triangle.fill", tone: .attention)
            }
            .padding(14)
        }
        .padding()
        .frame(maxHeight: .infinity)
        .background(Theme.background)
    }
}

#Preview("Light") { StatusLabelSample() }
#Preview("Dark") { StatusLabelSample().preferredColorScheme(.dark) }
#Preview("Largest text") { StatusLabelSample().dynamicTypeSize(.accessibility5) }
#endif
