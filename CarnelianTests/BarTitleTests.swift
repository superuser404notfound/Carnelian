import SwiftUI
import Testing
@testable import Carnelian

@MainActor
struct BarTitleTests {
    private func fits(_ title: String, _ buttons: [String], width: CGFloat = 390, _ size: DynamicTypeSize = .large) -> Bool {
        BarTitle.fits(title, between: buttons, width: width, textSize: size)
    }

    @Test func aShortTitleStaysInTheBar() {
        #expect(fits("New user", ["Cancel", "Save"]))
        #expect(fits("Change password", ["Cancel", "Save"]))
        #expect(fits("Neuer Benutzer", ["Abbrechen", "Speichern"]))
    }

    @Test func aTitleWithoutRoomLeavesTheBar() {
        #expect(!fits("Benutzer bearbeiten", ["Abbrechen", "Speichern"]))
        #expect(!fits("Neuer Benutzer", ["Abbrechen", "Speichern"], .xxxLarge))
    }

    @Test func aWideSheetHasRoomForAll() {
        #expect(fits("Benutzer bearbeiten", ["Abbrechen", "Speichern"], width: 700))
        #expect(fits("Benutzer bearbeiten", ["Abbrechen", "Speichern"], width: 700, .accessibility5))
    }
}
