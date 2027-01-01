import SwiftUI
import Testing
@testable import Carnelian

@MainActor
struct NavigationRowTests {
    private func height(_ detail: String, width: CGFloat, _ size: DynamicTypeSize, canWrap: Bool = false) -> CGFloat {
        let row = NavigationRow(symbol: "hourglass", title: Text(verbatim: "Benutzer warten auf Genehmigung"), detail: Text(verbatim: detail), detailCanWrap: canWrap)
        return UIHostingController(rootView: row.environment(\.dynamicTypeSize, size)).sizeThatFits(in: CGSize(width: width, height: .infinity)).height
    }

    /// Below each other, the digits of "12" read as two numbers. Four of them are taller than the title, so the row shows it.
    @Test(arguments: [(248, DynamicTypeSize.large), (288, .xxxLarge)]) func aNumberStaysOnOneLine(_ width: CGFloat, _ size: DynamicTypeSize) {
        let one = height("1", width: width, size)
        #expect(height("1234", width: width, size) < one * 1.5)
        // Proves that the row is narrow enough for the number to break.
        #expect(height("1234", width: width, size, canWrap: true) > height("1", width: width, size, canWrap: true) * 1.5)
    }
}
