import SwiftUI

/// A rounded surface. Rows bring their own padding, so separators can span the full width.
struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(Theme.ink)
        .background(Theme.card)
        .clipShape(.rect(cornerRadius: Theme.cardRadius))
    }
}

private struct CardSample: View {
    var body: some View {
        Card {
            Text(verbatim: "nas-basement")
                .font(.body.weight(.medium))
                .padding(14)
            Theme.separator.frame(height: 1)
            Text(verbatim: "100.92.14.3 · Linux")
                .foregroundStyle(Theme.secondaryInk)
                .padding(14)
        }
        .padding()
        .frame(maxHeight: .infinity)
        .background(Theme.background)
    }
}

#Preview("Light") { CardSample() }
#Preview("Dark") { CardSample().preferredColorScheme(.dark) }
#Preview("Largest text") { CardSample().dynamicTypeSize(.accessibility5) }
