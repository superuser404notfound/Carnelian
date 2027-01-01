import Foundation
import NetBirdKit
import Observation

/// One showing of the form for the own password. The three entries live only here, and only until the next attempt, a lock or
/// the end of the form.
@Observable final class PasswordModel: Identifiable, LockObserving {
    /// What is wrong with the new password. The server takes anything here, so the form is the only one that looks.
    enum Flaw: Hashable {
        case rule(PasswordRule)
        case tooLong
        case sameAsOld
        case notRepeated
    }

    enum Ending {
        case changed
        /// No answer. Either of the two may count now.
        case unknown
    }

    var old = ""
    var new = ""
    var repeated = ""
    private(set) var isSaving = false
    private(set) var problem: APIError?
    private(set) var ending: Ending?
    private(set) var attemptCount = 0

    /// What the server can store.
    static let maxBytes = 72

    @ObservationIgnored private let userID: User.ID
    @ObservationIgnored private let repository: UserRepository
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges

    init(userID: User.ID, repository: UserRepository, session: ServerSession) {
        self.userID = userID
        self.repository = repository
        reads = session.reads
        changes = session.changes
        reads.watch(self)
    }

    // MARK: The form

    /// All of them, in the order of the fields.
    var flaws: [Flaw] {
        var flaws = PasswordRule.broken(by: Secret(new)).map(Flaw.rule)
        if new.utf8.count > Self.maxBytes { flaws.append(.tooLong) }
        // Byte by byte, like the server. Swift takes two ways to write an accent for the same.
        if !new.isEmpty, new.utf8.elementsEqual(old.utf8) { flaws.append(.sameAsOld) }
        if !new.utf8.elementsEqual(repeated.utf8) { flaws.append(.notRepeated) }
        return flaws
    }

    /// Those worth a word already. An empty field speaks for itself.
    var visibleFlaws: [Flaw] {
        guard !new.isEmpty else { return [] }
        return flaws.filter { $0 != .notRepeated || !repeated.isEmpty }
    }

    var canSave: Bool { !isSaving && ending == nil && !old.isEmpty && flaws.isEmpty }
    var hasChanges: Bool { !(old.isEmpty && new.isEmpty && repeated.isEmpty) }

    // MARK: Forgetting

    func appDidLock() { clear() }
    /// When the form goes, whatever the reason.
    func leave() { clear() }
    private func clear() { (old, new, repeated) = ("", "", "") }

    // MARK: Saving

    /// Goes through to the end, also when the app locks meanwhile.
    func save() async {
        guard canSave else { return }
        let (old, new) = (Secret(old), Secret(new))
        // Before anything can fail.
        clear()
        isSaving = true
        problem = nil
        await changes.run(.password, isShown: { [reads] in !reads.isOver }) { deadline in
            do throws(APIError) {
                try await repository.limited(by: deadline).changeOwnPassword(id: userID, old: old, new: new)
                ending = .changed
                return true
            } catch {
                switch error {
                // The server can fail after it did its work.
                case .outcomeUnknown, .serverFailure: ending = .unknown
                default: problem = error
                }
                return false
            }
        }
        isSaving = false
        if ending == nil { attemptCount += 1 }
    }

    // MARK: What is left to say

    /// The reasons of NetBird 0.86.0, word for word. Anything else could come from a proxy that repeats the request, with both
    /// passwords in it, so it is not shown.
    static let knownReasons: Set = [
        "failed to update password: current password is incorrect",
        "failed to update password: new password must be different from current password",
        "failed to update password: users can only change their own password",
        "failed to update password: failed to get user: not found",
        "old password is required",
        "new password is required",
    ]

    static let unknownText = LocalizedStringResource("The server did not confirm it, so Carnelian does not know which password counts now. The next time you sign in, try the new one first and then the old one.", comment: "Sentences below 'The password may have been changed'. 'It' is that the password was changed. 'Counts' means: is valid.")
    static let failureTitle = LocalizedStringResource("The password was not changed", comment: "Error title above the form for the own password. The reason follows.")

    var reason: (text: LocalizedStringResource, quote: String?)? {
        guard let problem else { return nil }
        guard case .rejected(let message) = problem, !Self.knownReasons.contains(message) else { return problem.reasonForInvites }
        guard !message.isEmpty else {
            return (LocalizedStringResource("The server refused it and gave no reason.", comment: "Below 'The password was not changed'."), nil)
        }
        return (LocalizedStringResource("The server refused it. Carnelian does not show the server’s reason, because it does not know this one and there could be a password in it.", comment: "Below 'The password was not changed'."), nil)
    }
}

extension PasswordModel.Flaw {
    var text: LocalizedStringResource {
        switch self {
        case .rule(.length): LocalizedStringResource("It needs at least 8 characters.", comment: "Below the field for a new password.")
        case .rule(.digit): LocalizedStringResource("A digit is missing.", comment: "Below the field for a new password.")
        case .rule(.capital): LocalizedStringResource("A capital letter is missing.", comment: "Below the field for a new password.")
        case .rule(.special): LocalizedStringResource("A special character is missing.", comment: "Below the field for a new password.")
        case .tooLong: LocalizedStringResource("It is too long. The limit is 72 bytes. A letter from a to z is one byte, other letters are two or more, an emoji is four or more.", comment: "Below the field for a new password.")
        case .sameAsOld: LocalizedStringResource("It is the same as the old one.", comment: "Below the field for a new password.")
        case .notRepeated: LocalizedStringResource("The two new entries are not the same.", comment: "Below the field that repeats a new password.")
        }
    }
}
