import NetBirdKit
import SwiftUI

extension ModelList where M.ID == String {
    /// Nil if it is not there but may be one of the entries that could not be read.
    func has(_ id: M.ID) -> Bool? {
        items.contains { $0.id == id } ? true : skipped == 0 ? false : nil
    }
}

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

/// The states a list can be filtered by, with their numbers. `more` are filters of another kind, behind them.
struct StatusFilterBar<Status: Hashable & Sendable, More: View>: View {
    let all: LocalizedStringResource
    let statuses: [Status]
    @Binding var chosen: Status?
    /// On the iPhone the list already exists behind the menu, and stays behind an open page.
    let isCovered: Bool
    let title: (Status) -> LocalizedStringResource
    /// Nil stands for all.
    let count: (Status?) -> Int
    @ViewBuilder let more: More
    @State private var position = ScrollPosition()

    private static func position(of status: Status?) -> ScrollPosition {
        // "All" is the start of the bar.
        guard let status else { return ScrollPosition(edge: .leading) }
        return ScrollPosition(id: status, anchor: .leading)
    }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip(all, nil)
                ForEach(statuses, id: \.self) { status in chip(title(status), status).id(status) }
                more
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .scrollPosition($position)
        // The menu can choose a filter that would be off the screen at the start of the bar. SwiftUI loses the scroll
        // while the list is covered, and still in the moment it comes back.
        .task(id: isCovered) {
            try? await Task.sleep(for: .milliseconds(1))
            if !isCovered, !Task.isCancelled { position = Self.position(of: chosen) }
        }
        .onChange(of: chosen) {
            if !isCovered { withAnimation { position = Self.position(of: chosen) } }
        }
    }

    private func chip(_ title: LocalizedStringResource, _ status: Status?) -> some View {
        Button { chosen = status } label: {
            FilterChip(isOn: chosen == status) {
                Text(plain: title)
                Text(verbatim: count(status).formatted())
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen == status ? .isSelected : [])
    }
}

/// The search above a list.
struct SearchField: View {
    @Binding var text: String
    /// The heading above it, on a page with more than one.
    var section: LocalizedStringResource?

    private static let prompt = LocalizedStringResource("Search", comment: "In the search field above a list.")

    static func spoken(in section: LocalizedStringResource?) -> LocalizedStringResource {
        guard let section else { return prompt }
        return LocalizedStringResource("Search, \(String(localized: section))", comment: "VoiceOver label of a search field. The placeholder is the heading of its part of the page, for example 'Sources'.")
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.secondaryInk)
                .accessibilityHidden(true)
            // `Text(plain:)` brings a spoken label of its own, and the one of the prompt would win. Nothing here is from the server.
            TextField(text: $text, prompt: Text(Self.prompt).foregroundStyle(Theme.secondaryInk)) { Text(Self.spoken(in: section)) }
                .accessibilityLabel(Text(Self.spoken(in: section)))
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
