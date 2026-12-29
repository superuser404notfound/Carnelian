import LinkPresentation
import NetBirdKit
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Carnelian

final class FakePasteboard: PasteboardAccess {
    private(set) var items: [[String: Any]]?
    private(set) var options: [UIPasteboard.OptionsKey: Any] = [:]

    func setItems(_ items: [[String: Any]], options: [UIPasteboard.OptionsKey: Any]) { (self.items, self.options) = (items, options) }
}

private let link = Secret("https://nb.example.com/invite?token=nbi_made-up")

@Suite(.timeLimit(.minutes(1)))
struct SecretTests {
    private func shown() -> ShownSecret { ShownSecret(link, kind: .inviteLink(email: "kim@example.com", expiresAt: nil)) }

    @Test(arguments: [true, false]) func aSecretGoesWithTheLock(_ byLocking: Bool) async throws {
        let scene = try await PeerScene()
        let secret = shown()
        try scene.session.reads.watch(secret)
        let shared = SharedSecret(secret)
        #expect(secret.text == link.text)
        // Every way out of a session, not only the lock.
        if byLocking { scene.model.lock() } else { try scene.session.reads.end() }
        #expect(secret.text == nil)
        let sheet = UIActivityViewController(activityItems: [], applicationActivities: nil)
        #expect(shared.activityViewController(sheet, itemForActivityType: nil) == nil)
        #expect(secret.closeWarning {} == nil)
        #expect(secret.shareWarning {} == nil)
        let pasteboard = FakePasteboard()
        secret.copy(to: pasteboard)
        #expect(pasteboard.items == nil)
        #expect(!secret.wasTaken)
    }

    @Test func aSecretAfterTheEndIsEmptyFromTheStart() async throws {
        let scene = try await PeerScene()
        let reads = try scene.session.reads
        scene.model.lock()
        let secret = shown()
        reads.watch(secret)
        #expect(secret.text == nil)
    }

    @Test func aCopiedSecretStaysOnThisDevice() throws {
        let pasteboard = FakePasteboard()
        let now = Date(timeIntervalSince1970: 1_000)
        SecretClipboard.copy(link.text, to: pasteboard, now: now)
        #expect(pasteboard.items?.count == 1)
        #expect(pasteboard.items?.first?[UTType.utf8PlainText.identifier] as? String == link.text)
        #expect(pasteboard.options[.localOnly] as? Bool == true)
        #expect(pasteboard.options[.expirationDate] as? Date == now.addingTimeInterval(60))
        #expect(pasteboard.options.count == 2)
    }

    /// With a real pasteboard, but one that belongs only to this test.
    @Test func clearingLeavesNothing() {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        SecretClipboard.copy(link.text, to: pasteboard)
        #expect(pasteboard.string == link.text)
        SecretClipboard.clear(pasteboard)
        #expect(pasteboard.numberOfItems == 0)
    }

    @Test func doneAsksIfNothingWasTaken() async throws {
        let secret = shown()
        var closes = 0
        let question = try #require(secret.closeWarning { closes += 1 })
        #expect(text(question.consequence).hasPrefix("You have neither copied nor shared it"))
        await question.perform()
        #expect(closes == 1)

        // Only looking at the share sheet takes nothing.
        secret.shared(isCompleted: false)
        #expect(secret.closeWarning {} != nil)
        secret.shared(isCompleted: true)
        #expect(secret.closeWarning {} == nil)

        let other = shown()
        other.copy(to: FakePasteboard())
        #expect(other.wasTaken)
        #expect(other.closeWarning {} == nil)
    }

    @Test(arguments: [ShownSecret.Kind.inviteLink(email: "kim@example.com", expiresAt: nil), .password(email: "kim@example.com")])
    func sharingSaysWhatItMeans(_ kind: ShownSecret.Kind) async throws {
        let secret = ShownSecret(Secret("made-up"), kind: kind)
        var shares = 0
        let question = try #require(secret.shareWarning { shares += 1 })
        #expect(text(question.consequence).hasPrefix("Whoever has this"))
        #expect(shares == 0)
        await question.perform()
        #expect(shares == 1)
        // The question alone gives nothing away.
        #expect(!secret.wasTaken)
    }

    @Test func aSecretHidesItself() {
        let secret = shown()
        var dump = ""
        Swift.dump(secret, to: &dump)
        #expect(!dump.contains("made-up"))
        #expect(!"\(secret)".contains("made-up"))
        #expect(!text(secret.kind.spoken).contains("made-up"))
        let sheet = UIActivityViewController(activityItems: [], applicationActivities: nil)
        #expect(SharedSecret(secret).activityViewControllerPlaceholderItem(sheet) as? String == "")
        #expect(SharedSecret(secret).activityViewControllerLinkMetadata(sheet)?.title == "Invite link")
    }
}
