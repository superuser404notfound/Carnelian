import NetBirdKit
import SwiftUI

extension ModelList {
    var skippedNote: LocalizedStringResource? {
        skipped == 0 ? nil : LocalizedStringResource("\(skipped) entries could not be read and are missing here.", comment: "Note above a list. The placeholder is the number of entries in an answer of the server that the app does not understand.")
    }
}

extension String {
    /// The order of every list. Nil if both are the same there.
    func isListed(before other: String) -> Bool? {
        switch localizedStandardCompare(other) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: nil
        }
    }
}

/// One choice of a filter bar, or a menu in it.
struct FilterChip<Content: View>: View {
    let isOn: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 6) {
            // Not by colour alone.
            if isOn {
                Image(systemName: "checkmark")
                    .font(.footnote.bold())
                    .accessibilityHidden(true)
            }
            content
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(isOn ? Theme.onAccent : Theme.ink)
        .padding(.horizontal, 14)
        .frame(minWidth: 44, minHeight: 44)
        .background(isOn ? Theme.accent : Theme.card, in: .capsule)
        .contentShape(.capsule)
        .accessibilityElement(children: .combine)
    }
}

/// The search above a list.
struct SearchField: View {
    let prompt: LocalizedStringResource
    @Binding var text: String

    init(_ prompt: LocalizedStringResource, text: Binding<String>) {
        self.prompt = prompt
        _text = text
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.secondaryInk)
                .accessibilityHidden(true)
            // With a prompt of its own a field tells VoiceOver only that, so the prompt says what the field is for.
            TextField(text: $text, prompt: Text(plain: prompt).foregroundStyle(Theme.secondaryInk)) { Text(plain: prompt) }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .frame(minHeight: 48)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.secondaryInk)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Clear the search", comment: "VoiceOver label of the button that empties a search field."))
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, text.isEmpty ? 14 : 2)
        .background(Theme.card, in: .rect(cornerRadius: Theme.cardRadius))
        .overlay { RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.separator) }
    }
}

/// The latest load failed, and what is on screen may be old.
struct NotLoaded: View {
    let title: LocalizedStringResource
    let problem: APIError

    init(_ title: LocalizedStringResource, problem: APIError) {
        self.title = title
        self.problem = problem
    }

    var body: some View {
        let text = ErrorText(problem)
        Notice {
            Text(plain: title)
                .font(.headline)
            Text(plain: text.advice)
            if let quote = text.quote { Text(verbatim: quote) }
        }
    }
}
