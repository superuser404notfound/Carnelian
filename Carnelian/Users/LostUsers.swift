import Foundation
import NetBirdKit
import Observation

/// New users and invites that one form asked for and the server did not confirm. On its own, because it outlives the form:
/// `LostUserForms` goes on with it.
@Observable final class LostUsers {
    struct Attempt {
        let way: NewUserModel.Way?
        let name, email: String
        var idsBefore: Set<String> = []
        /// What the list said about it last.
        fileprivate(set) var saved = NewUserModel.Saved.unknown

        var isInvite: Bool { way == .link }
        /// What a text calls it. A service user has no address.
        var label: String { email.isEmpty ? name : email }

        /// An invite and a user with the same address are two things.
        func isFor(_ other: Attempt) -> Bool {
            isInvite == other.isInvite && (email.isEmpty ? name == other.name : email.lowercased() == other.email.lowercased())
        }
    }

    struct Found {
        let id: String
        let attempt: Attempt
        let ending: NewUserModel.Ending
    }

    /// The latest last. They stay: a slow server can still make one after a list without it.
    private(set) var open: [Attempt] = []
    /// Those that turned up and that nobody has said yet, the latest first.
    private(set) var found: [Found] = []
    /// The form is gone, and the list has to say it from now on.
    fileprivate(set) var isClosed = false

    /// The one that matters most for what to say.
    var worst: Attempt? { open.last { $0.saved == .unknown } ?? open.last }
    var isEmpty: Bool { open.isEmpty && found.isEmpty }

    func add(_ attempt: Attempt) { open.append(attempt) }
    func takeFound() -> Found? { found.isEmpty ? nil : found.removeFirst() }

    func has(invites isInvite: Bool) -> Bool { open.contains { $0.isInvite == isInvite } }

    /// No list came, so nobody knows.
    func listFailed(invites isInvite: Bool) { for index in open.indices where open[index].isInvite == isInvite { open[index].saved = .unknown } }

    fileprivate func forgetFound(_ id: String) { found.removeAll { $0.id == id } }

    /// `knownIDs` are on the server and belong to an attempt already. What is for the same as `out` has to wait for its answer.
    fileprivate func settle<Model: RawModel>(
        _ list: ModelList<Model>, isInvite: Bool, knownIDs: inout Set<String>, out: Attempt?, isIt: (Model, Attempt) -> Bool, ending: (Model, Attempt) -> NewUserModel.Ending
    ) where Model.ID == String {
        // Somebody else deleted it meanwhile.
        found.removeAll { $0.attempt.isInvite == isInvite && list.has($0.id) == false }
        var left: [Attempt] = []
        for var attempt in open.reversed() {
            guard attempt.isInvite == isInvite else {
                left.append(attempt)
                continue
            }
            if out?.isFor(attempt) == true {
                // What it said before does not fit this list. If none comes after the answer, nobody knows.
                attempt.saved = .unknown
                left.append(attempt)
                continue
            }
            let same = list.items.filter { isIt($0, attempt) }
            // Names can come twice, so one from before does not count.
            if let new = same.first(where: { !attempt.idsBefore.contains($0.id) && !knownIDs.contains($0.id) }) {
                knownIDs.insert(new.id)
                found.append(Found(id: new.id, attempt: attempt, ending: ending(new, attempt)))
                continue
            }
            // An address is there only once, so this one was for the same.
            if attempt.way != nil, same.contains(where: { knownIDs.contains($0.id) && !attempt.idsBefore.contains($0.id) }) { continue }
            let isTaken = attempt.way != nil && !same.isEmpty
            // The server refuses a second invite for an address, so an older one rules the new one out, whatever could not be read.
            attempt.saved = isInvite && isTaken ? .taken : list.skipped > 0 ? .unknown : isTaken ? .taken : .notThere
            left.append(attempt)
        }
        open = left.reversed()
    }
}

/// What the forms of one session have left open. Every list settles it, whoever loads it, and it stays until it turns up.
@Observable final class LostUserForms {
    private var forms: [LostUsers] = []
    /// Counts what turned up after its form was gone.
    private(set) var noticeCount = 0
    @ObservationIgnored private var knownIDs: Set<String> = []
    /// The request is out, and no answer has come yet. A list can have the new one before, and it would look like a lost one.
    @ObservationIgnored private var out: LostUsers.Attempt?
    @ObservationIgnored private var hasLeftAlone = false

    func isOut(_ attempt: LostUsers.Attempt) { (out, hasLeftAlone) = (attempt, false) }

    /// True if a list came meanwhile and could not settle everything.
    @discardableResult func isAnswered() -> Bool {
        out = nil
        return hasLeftAlone
    }

    func add(_ form: LostUsers) { forms.append(form) }

    /// The server confirmed this one, so it is none of the lost ones.
    func know(_ id: String) {
        knownIDs.insert(id)
        forgetFound(id)
        isAnswered()
    }

    /// Nothing is left to say about it.
    func forgetFound(_ id: String) { forms.forEach { $0.forgetFound(id) } }

    func formClosed(_ form: LostUsers) {
        form.isClosed = true
        forms.removeAll { $0.isClosed && $0.isEmpty }
    }

    func settle(_ list: ModelList<UserInvite>) {
        settle(list, isInvite: true, isIt: { $0.email?.lowercased() == $1.email.lowercased() }) { .inviteWithoutLink(email: $1.email) }
    }

    func settle(_ list: ModelList<User>) {
        settle(list, isInvite: false, isIt: { user, attempt in
            attempt.way == nil ? user.isServiceUser == true && user.name == attempt.name : user.email?.lowercased() == attempt.email.lowercased()
        }) { .found($0, mayHavePassword: $1.way == .password) }
    }

    private func settle<Model: RawModel>(
        _ list: ModelList<Model>, isInvite: Bool, isIt: (Model, LostUsers.Attempt) -> Bool, ending: (Model, LostUsers.Attempt) -> NewUserModel.Ending
    ) where Model.ID == String {
        if let out, out.isInvite == isInvite, forms.contains(where: { $0.open.contains(where: out.isFor) }) { hasLeftAlone = true }
        // The latest first: the form that is open has to say what came of it.
        for form in forms.reversed() {
            let before = form.found.count
            form.settle(list, isInvite: isInvite, knownIDs: &knownIDs, out: out, isIt: isIt, ending: ending)
            if form.isClosed, form.found.count > before { noticeCount += 1 }
        }
    }

    // MARK: Above the list

    struct Report {
        let title: LocalizedStringResource
        let sentences: [LocalizedStringResource]
    }

    /// Those that turned up, as long as they are there, and one for all that are open in the same list.
    func reports(in session: ServerSession, users: ModelList<User>?, invites: ModelList<UserInvite>?) -> [Report] {
        let closed = forms.filter(\.isClosed)
        return [true, false].flatMap { isInvite -> [Report] in
            let here = closed.flatMap(\.found).filter { $0.attempt.isInvite == isInvite && (isInvite ? invites?.has($0.id) : users?.has($0.id)) != false }.compactMap { found in
                NewUserModel.words(for: found.ending, in: session).map { Report(title: $0.title, sentences: [$0.text]) }
            }
            let open = closed.flatMap(\.open).filter { $0.isInvite == isInvite }
            guard !open.isEmpty else { return here }
            return here + [Report(title: isInvite ? NewUserModel.maybeInvited : NewUserModel.maybeCreated, sentences: [
                LocalizedStringResource("This is about \(PeerQuestions.names(Array(Set(open.map(\.label))))).", comment: "Notice above the list of users, after the form for a new user was closed. The placeholder is one or more email addresses or names of new users that the server did not confirm."),
                open.contains { $0.saved == .unknown }
                    ? LocalizedStringResource("The server did not confirm it, and Carnelian could not find out whether it worked. Load the lists of users and invites again before you try once more.", comment: "Notice above the list of users, after the form for a new user was closed. Creating a user or an invite was tried. 'It' is what was tried, not the thing itself.")
                    : LocalizedStringResource("The server did not confirm it, and the list has no new one so far. A slow server can still create it, so load the lists of users and invites again before you try once more.", comment: "Notice above the list of users, after the form for a new user was closed. The first 'it' is that the entry was created. 'New one' and the second 'it' are a user or an invite, 'a new entry' is fine."),
            ])]
        }
    }
}
