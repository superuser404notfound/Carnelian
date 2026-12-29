import SwiftUI

/// What is left to say after changes were sent, at the top of a page or a list.
struct ReportNotice: View {
    let title: LocalizedStringResource
    let sentences: [LocalizedStringResource]

    var body: some View {
        Notice {
            Text(plain: title)
                .font(.headline)
            ForEach(sentences.indices, id: \.self) { Text(plain: sentences[$0]) }
        }
    }
}

extension View {
    /// Goes up to the notice and reads it out whenever `count` says that there is a new one. The page may be scrolled
    /// to anywhere then. `sentences` is empty if the new one is not a report.
    func showsReport(_ count: Int, at position: Binding<ScrollPosition>, sentences: @escaping () -> [LocalizedStringResource]) -> some View {
        onChange(of: count) {
            let sentences = sentences()
            guard !sentences.isEmpty else { return }
            withAnimation { position.wrappedValue.scrollTo(edge: .top) }
            announce(sentences)
        }
    }
}

/// For VoiceOver.
func announce(_ sentences: [LocalizedStringResource]) {
    AccessibilityNotification.Announcement(sentences.map { String(localized: $0) }.joined(separator: " ")).post()
}
