import CryptoKit
import Foundation
import LocalAuthentication
import NetBirdKit
import UserNotifications

/// The system's notifications, behind a protocol so tests ask nobody.
nonisolated protocol Notifying: Sendable {
    /// iOS shows its question once. After that this returns the earlier answer.
    func askForPermission() async -> Bool
    func add(_ request: UNNotificationRequest) async throws
    /// Also takes away those already shown.
    func remove(_ identifiers: [String])
    func pending() async -> [String]
}

nonisolated struct SystemNotifications: Notifying {
    func askForPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func add(_ request: UNNotificationRequest) async throws { try await UNUserNotificationCenter.current().add(request) }

    func remove(_ identifiers: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func pending() async -> [String] { await UNUserNotificationCenter.current().pendingNotificationRequests().map(\.identifier) }
}

/// Reminders before a login expires, seven days and one day ahead. They show on the lock screen, so they never say
/// which server it is.
nonisolated struct TokenExpiry: Sendable {
    private static let leads = [7, 1]

    var notifications: any Notifying = SystemNotifications()
    var now: @Sendable () -> Date = { .now }

    /// Those that are still to come.
    func reminders(before expiry: Date) -> [(days: Int, date: Date)] {
        Self.leads
            .map { (days: $0, date: expiry.addingTimeInterval(-Double($0) * 86400)) }
            .filter { $0.date > now() }
    }

    /// Replaces the reminders of an earlier login. False if the user does not allow notifications, or iOS took none.
    func schedule(for address: ServerAddress, on expiry: Date) async -> Bool {
        guard await notifications.askForPermission() else { return false }
        removeReminders(for: address)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        do {
            for (days, date) in reminders(before: expiry) {
                let content = UNMutableNotificationContent()
                content.title = String(localized: "A login expires soon", comment: "Title of a notification. It must not name the server.")
                content.body = days == 1
                    ? String(localized: "One of your server logins expires in one day. Open Carnelian and sign in again.", comment: "Text of a notification one day before an access token expires. It must not name the server.")
                    : String(localized: "One of your server logins expires in seven days. Open Carnelian and sign in again.", comment: "Text of a notification seven days before an access token expires. It must not name the server.")
                content.sound = .default
                var moment = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
                // Otherwise it would move when the user travels.
                moment.calendar = calendar
                moment.timeZone = .gmt
                let trigger = UNCalendarNotificationTrigger(dateMatching: moment, repeats: false)
                try await notifications.add(UNNotificationRequest(identifier: Self.identifier(address, days), content: content, trigger: trigger))
            }
            return true
        } catch {
            SafeLog.event("reminder not scheduled", code: (error as NSError).code)
            return false
        }
    }

    func isScheduled(for address: ServerAddress) async -> Bool {
        let pending = await notifications.pending()
        return Self.leads.contains { pending.contains(Self.identifier(address, $0)) }
    }

    func removeReminders(for address: ServerAddress) {
        notifications.remove(Self.leads.map { Self.identifier(address, $0) })
    }

    /// Hashed, because the system keeps it outside of the app's keychain.
    private static func identifier(_ address: ServerAddress, _ days: Int) -> String {
        "token-expiry.\(Data(SHA256.hash(data: Data(address.origin.utf8))).base64EncodedString()).\(days)"
    }
}

/// Keeps the reminders in step with the logins, whoever deletes or replaces one.
nonisolated struct LoginsWithReminders: CredentialStoring {
    let logins: any CredentialStoring
    let expiry: TokenExpiry

    func save(_ login: StoredLogin, for address: ServerAddress) throws(CredentialError) {
        try logins.save(login, for: address)
        // They belong to the login before.
        expiry.removeReminders(for: address)
    }

    func load(for address: ServerAddress, context: LAContext) async throws(CredentialError) -> StoredLogin? {
        try await logins.load(for: address, context: context)
    }

    func delete(for address: ServerAddress) throws(CredentialError) {
        try logins.delete(for: address)
        expiry.removeReminders(for: address)
    }
}
