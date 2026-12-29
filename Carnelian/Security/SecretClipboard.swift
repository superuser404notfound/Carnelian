import UIKit
import UniformTypeIdentifiers

/// The part of a pasteboard the app uses. It only writes, so nothing here can read what somebody copied elsewhere.
protocol PasteboardAccess {
    func setItems(_ items: [[String: Any]], options: [UIPasteboard.OptionsKey: Any])
}

extension UIPasteboard: PasteboardAccess {}

/// The only way a secret of the app gets into the clipboard.
enum SecretClipboard {
    static let lifetime: TimeInterval = 60

    /// Not for the user's other devices, and iOS takes it out after a minute, also while the app is locked or gone.
    static func copy(_ secret: String, to pasteboard: any PasteboardAccess = UIPasteboard.general, now: Date = .now) {
        pasteboard.setItems(
            [[UTType.utf8PlainText.identifier: secret]],
            options: [.localOnly: true, .expirationDate: now.addingTimeInterval(lifetime)]
        )
    }

    /// Without looking what is in there, that would make iOS ask or tell the user.
    static func clear(_ pasteboard: any PasteboardAccess = UIPasteboard.general) { pasteboard.setItems([], options: [:]) }
}
