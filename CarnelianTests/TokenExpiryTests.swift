import Foundation
import NetBirdKit
import Testing
import UserNotifications
@testable import Carnelian

@Suite(.timeLimit(.minutes(1)))
struct TokenExpiryTests {
    private let notifications = FakeNotifications()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86400

    private var expiry: TokenExpiry { TokenExpiry(notifications: notifications, now: { [now] in now }) }

    private func fireDates() throws -> [TimeInterval] {
        try notifications.requests.map { request in
            let trigger = try #require(request.trigger as? UNCalendarNotificationTrigger)
            #expect(!trigger.repeats)
            return try #require(Calendar(identifier: .gregorian).date(from: trigger.dateComponents)).timeIntervalSince(now) / day
        }.sorted()
    }

    @Test func remindersComeSevenDaysAndOneDayBefore() async throws {
        let address = try ServerAddress(parsing: "nas.local")
        #expect(await expiry.schedule(for: address, on: now + 90 * day))
        #expect(try fireDates() == [83, 89])
        for request in notifications.requests {
            let everything = [request.content.title, request.content.subtitle, request.content.body, request.identifier].joined(separator: " ")
            #expect(!request.content.body.isEmpty)
            #expect(!everything.localizedCaseInsensitiveContains("nas"))
            #expect(request.content.userInfo.isEmpty)
        }
        #expect(Set(notifications.requests.map(\.content.body)).count == 2)
    }

    @Test func shortTokenGetsOnlyTheReminderThatFits() async throws {
        #expect(await expiry.schedule(for: try ServerAddress(parsing: "nas.local"), on: now + 3 * day))
        #expect(try fireDates() == [2])
    }

    @Test func aTokenForOneDayGetsNone() async throws {
        #expect(expiry.reminders(before: now + day).isEmpty)
        #expect(expiry.reminders(before: now - day).isEmpty)
    }

    @Test func aRefusedPermissionSchedulesNothing() async throws {
        notifications.refuse()
        #expect(await !expiry.schedule(for: try ServerAddress(parsing: "nas.local"), on: now + 90 * day))
        #expect(notifications.requests.isEmpty)
    }

    @Test func aNewLoginReplacesTheRemindersAndARemovedOneTakesThemAlong() async throws {
        let (home, work) = (try ServerAddress(parsing: "home.local"), try ServerAddress(parsing: "work.local"))
        let credentials = FakeCredentials(gate: Gate())
        let logins = LoginsWithReminders(logins: credentials, expiry: expiry)
        _ = await expiry.schedule(for: home, on: now + 90 * day)
        _ = await expiry.schedule(for: work, on: now + 90 * day)
        #expect(notifications.requests.count == 4)

        // The old dates are wrong from here on, also if the user wants no new ones.
        try logins.save(secret, for: home)
        #expect(credentials.login(for: home) == secret)
        #expect(notifications.requests.count == 2)
        _ = await expiry.schedule(for: home, on: now + 3 * day)
        _ = await expiry.schedule(for: home, on: now + 3 * day)
        #expect(notifications.requests.count == 3)

        try logins.delete(for: work)
        #expect(credentials.login(for: work) == nil)
        #expect(notifications.requests.count == 1)
    }

    @Test func asksOnlyWhenTheUserWantsToBeReminded() async throws {
        let scene = try ConnectScene()
        let model = await scene.connectToBrowserStep()
        await model.signInWithBrowser()
        #expect(model.reminder == .offered)
        #expect(scene.notifications.questions == 0)
        await model.remind()
        #expect(model.reminder == .scheduled)
        #expect(scene.notifications.questions == 1)
        #expect(scene.notifications.requests.count == 2)
    }

    @Test func aRefusalIsNoError() async throws {
        let scene = try ConnectScene()
        scene.notifications.refuse()
        let model = await scene.connectToBrowserStep()
        await model.signInWithBrowser()
        await model.remind()
        #expect(model.reminder == .refused)
        #expect(model.problem == nil)
        #expect(model.step == .done)
        #expect(scene.saved != nil)
    }

    /// Dates of Russian, Ukrainian, Croatian and Hungarian end with a period already.
    @Test(arguments: Bundle.main.localizations.filter { $0 != "Base" }, ["This login expires on %@.", "This login expired on %@."])
    func theDateIsFollowedByOnePeriod(language: String, key: String) throws {
        let texts = try #require(Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)))
        let date = Date(timeIntervalSince1970: 1_801_126_800).formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier: language)))
        let text = String(format: texts.localizedString(forKey: key, value: nil, table: nil), date)
        #expect(text.contains(date))
        #expect(!text.hasSuffix(".."))
    }
}
