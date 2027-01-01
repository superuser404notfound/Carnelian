import Foundation
import NetBirdKit
import Observation

/// New users and invites that one form asked for and the server did not confirm. On its own, because it outlives the form: the
/// list goes on with it.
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
        let attempt: Attempt
        let ending: NewUserModel.Ending
    }

    /// The latest last. They stay: a slow server can still make one after a list without it.
    private(set) var open: [Attempt] = []
    /// Those that turned up and that nobody has said yet, the latest first.
    private var found: [Found] = []
    /// What is on the server now and belongs to an attempt.
    @ObservationIgnored private var knownIDs: Set<String> = []
    /// Until the next whole list after these, there is something to say about them.
    private var versions: (invites: Int, users: Int) = (0, 0)
    @ObservationIgnored private let users: UserStore
    @ObservationIgnored private let invites: InviteStore

    init(users: UserStore, invites: InviteStore) {
        self.users = users
        self.invites = invites
    }

    /// The one that matters most for what to say.
    var worst: Attempt? { open.last { $0.saved == .unknown } ?? open.last }
    var isEmpty: Bool { open.isEmpty && found.isEmpty }

    func add(_ attempt: Attempt) { open.append(attempt) }
    /// The server confirmed this one, so it is none of the lost ones.
    func know(_ id: String) { knownIDs.insert(id) }
    func takeFound() -> Found? { found.isEmpty ? nil : found.removeFirst() }

    /// Loads the lists that can have them.
    func look() async {
        if has(invites: true) {
            let hasLoaded = await invites.load()
            settle(hasLoaded ? invites.list : nil)
            noteVersions()
        }
        if has(invites: false) {
            let hasLoaded = await users.load()
            settle(hasLoaded ? users.list : nil)
            noteVersions()
        }
    }

    func has(invites isInvite: Bool) -> Bool { open.contains { $0.isInvite == isInvite } }

    /// Nil if no list came.
    func settle(_ list: ModelList<UserInvite>?) {
        settle(list, isInvite: true, isIt: { $0.email?.lowercased() == $1.email.lowercased() }) { .inviteWithoutLink(email: $1.email) }
    }

    func settle(_ list: ModelList<User>?) {
        settle(list, isInvite: false, isIt: { user, attempt in
            attempt.way == nil ? user.isServiceUser == true && user.name == attempt.name : user.email?.lowercased() == attempt.email.lowercased()
        }) { .found($0, mayHavePassword: $1.way == .password) }
    }

    private func settle<Model: RawModel>(
        _ list: ModelList<Model>?, isInvite: Bool, isIt: (Model, Attempt) -> Bool, ending: (Model, Attempt) -> NewUserModel.Ending
    ) where Model.ID == String {
        var left: [Attempt] = []
        for var attempt in open.reversed() {
            guard attempt.isInvite == isInvite else {
                left.append(attempt)
                continue
            }
            let same = list?.items.filter { isIt($0, attempt) } ?? []
            // Names can come twice, so one from before does not count.
            if let new = same.first(where: { !attempt.idsBefore.contains($0.id) && !knownIDs.contains($0.id) }) {
                knownIDs.insert(new.id)
                found.append(Found(attempt: attempt, ending: ending(new, attempt)))
                continue
            }
            // An address is there only once, so this one was for the same.
            if attempt.way != nil, same.contains(where: { knownIDs.contains($0.id) }) { continue }
            let isTaken = attempt.way != nil && !same.isEmpty
            attempt.saved = list.map { isInvite && isTaken ? .taken : $0.skipped > 0 ? .unknown : isTaken ? .taken : .notThere } ?? .unknown
            left.append(attempt)
        }
        open = left.reversed()
    }

    // MARK: Above the list

    struct Report {
        let title: LocalizedStringResource
        let sentences: [LocalizedStringResource]
    }

    /// The form is gone, and the list has to say it from now on.
    func noteVersions() { versions = (invites.completeVersion, users.completeVersion) }

    /// One for each list that can settle it, besides those that turned up. The next whole list ends them.
    func reports(in session: ServerSession) -> [Report] {
        [true, false].flatMap { isInvite -> [Report] in
            guard isInvite ? versions.invites == invites.completeVersion : versions.users == users.completeVersion else { return [] }
            let here = found.filter { $0.attempt.isInvite == isInvite }.compactMap { found in
                NewUserModel.words(for: found.ending, in: session).map { Report(title: $0.title, sentences: [$0.text]) }
            }
            let open = open.filter { $0.isInvite == isInvite }
            guard !open.isEmpty else { return here }
            return here + [Report(title: isInvite ? NewUserModel.maybeInvited : NewUserModel.maybeCreated, sentences: [
                LocalizedStringResource("This is about \(PeerQuestions.names(Array(Set(open.map(\.label))))).", comment: "Notice above the list of users, after the form for a new user was closed. The placeholder is one or more email addresses or names of new users that the server did not confirm."),
                open.contains { $0.saved == .unknown }
                    ? LocalizedStringResource("The server did not confirm it, and Carnelian could not find out whether it worked. Load the lists of users and invites again before you try once more.", comment: "Notice above the list of users, after the form for a new user was closed.")
                    : LocalizedStringResource("The server did not confirm it, and the list has no new one so far. A slow server can still create it, so load the lists of users and invites again before you try once more.", comment: "Notice above the list of users, after the form for a new user was closed. 'It' is a user or an invite."),
            ])]
        }
    }
}
