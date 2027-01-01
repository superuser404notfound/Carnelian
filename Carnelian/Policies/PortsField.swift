import NetBirdKit
import SwiftUI

extension Character {
    /// Also the commas of Chinese and Japanese keyboards.
    var isListComma: Bool { self == "," || self == "，" || self == "、" }
}

/// The ports of a policy as somebody types them, for example "80, 443, 1000-2000".
enum PortsText {
    enum Problem: Error, Equatable {
        /// With the part that is wrong.
        case unreadable(String), outOfRange(String), backwards(String)
    }

    /// Nothing typed is every port. Text without a port in it is not nothing.
    static func read(_ text: String) -> Result<[PortRange], Problem> {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .success([]) }
        let parts = text.split(whereSeparator: \.isListComma).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return .failure(.unreadable(text)) }
        var ports: [PortRange] = []
        for part in parts {
            switch range(part) {
            case .success(let range): if !ports.contains(range) { ports.append(range) }
            case .failure(let problem): return .failure(problem)
            }
        }
        return .success(ports)
    }

    private static func range(_ part: String) -> Result<PortRange, Problem> {
        // Some keyboards make a longer dash of two short ones, others have a wide one.
        let ends = part.split(omittingEmptySubsequences: false) { $0 == "-" || $0 == "–" || $0 == "－" }.map { digits($0.trimmingCharacters(in: .whitespaces)) }
        guard ends.count <= 2, let first = ends.first, let last = ends.last, let first, let last else { return .failure(.unreadable(part)) }
        guard let start = Int(first), let end = Int(last), (1...65_535).contains(start), (1...65_535).contains(end) else { return .failure(.outOfRange(part)) }
        return start <= end ? .success(PortRange(start: start, end: end)) : .failure(.backwards(part))
    }

    /// In the digits of any language. Nil if there is anything else.
    private static func digits(_ text: String) -> String? {
        let digits = text.map(\.wholeNumberValue)
        guard !digits.isEmpty, digits.allSatisfy({ $0.map((0...9).contains) == true }) else { return nil }
        return digits.compactMap { $0.map(String.init) }.joined()
    }

    static func text(_ ports: [PortRange]) -> String {
        ports.map { $0.start == $0.end ? "\($0.start)" : "\($0.start)-\($0.end)" }.joined(separator: ", ")
    }

    /// Whether every port of `old` is in `new`.
    static func covers(_ new: [PortRange], _ old: [PortRange]) -> Bool {
        if new.isEmpty { return true }
        let all = [PortRange(start: 1, end: 65_535)], new = new.sorted { $0.start < $1.start }
        return (old.isEmpty ? all : old).allSatisfy { range in
            // The first port that is not found yet.
            var open = range.start
            for part in new where part.start <= open { open = max(open, part.end + 1) }
            return open > range.end
        }
    }
}

struct PortsField: View {
    @Binding var text: String
    let problem: PortsText.Problem?
    let note: LocalizedStringResource

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Field(PolicyText.portsTitle) {
                TextField(text: $text) { Text(plain: PolicyText.portsTitle) }
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
            }
            if let problem { FieldHint(Self.hint(problem)) } else { FormExplanation(note) }
        }
    }

    static let allPorts = LocalizedStringResource("Nothing entered means all ports.", comment: "Below the empty field for the ports of a policy.")
    static let example = LocalizedStringResource("For example 80, 443, 1000-2000. Nothing entered means all ports.", comment: "Below the field for the ports of a policy.")

    private static func hint(_ problem: PortsText.Problem) -> LocalizedStringResource {
        switch problem {
        case .unreadable(let part): LocalizedStringResource("“\(part.withBreakPoints)” is not a port. Write ports like 80, 443, 1000-2000.", comment: "Below the field for the ports of a policy. The placeholder is the part that cannot be read.")
        case .outOfRange(let part): LocalizedStringResource("“\(part.withBreakPoints)” does not work. Ports go from 1 to 65535.", comment: "Below the field for the ports of a policy. The placeholder is the part that is wrong.")
        case .backwards(let part): LocalizedStringResource("“\(part.withBreakPoints)” starts after its end. Write the lower port first.", comment: "Below the field for the ports of a policy. The placeholder is a range such as 90-80.")
        }
    }
}
