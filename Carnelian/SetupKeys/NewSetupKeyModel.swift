import Foundation
import NetBirdKit
import Observation

/// One showing of the form for a new setup key. Never sends a second time by itself.
@Observable final class NewSetupKeyModel: Identifiable {
    /// What is on the server after an attempt that left the form open.
    enum Saved {
        case nothing
        /// Only the list can settle it.
        case unknown
        /// The server did not confirm it, and its list does not have it.
        case notThere
    }

    /// What there is to show instead of the form.
    enum Ending {
        case secret(ShownSecret, SetupKey.ID)
        /// The server did not confirm it, but there is a new one with the name now. The key itself is lost.
        case found(SetupKey)
    }

    static let defaultDays = 7

    var name = ""
    var isReusable = false
    /// As text, because an empty field means something, and a number field keeps the old number for what it cannot read.
    var limitText = ""
    var neverExpires = false
    var days: Int? = NewSetupKeyModel.defaultDays
    var autoGroupIDs: Set<NetBirdGroup.ID> = []
    var isEphemeral = false
    var allowsExtraDNSLabels = false

    /// For the choice, by name and without All. Nil if they could not be read.
    private(set) var groups: [NetBirdGroup]?
    private(set) var isSaving = false
    private(set) var saved = Saved.nothing
    private(set) var problem: APIError?
    private(set) var ending: Ending?
    private(set) var attemptCount = 0
    /// Nothing was sent, because one of the chosen groups is gone or could not be checked.
    private var groupsWereRefused = false

    /// What was sent last and not confirmed.
    @ObservationIgnored private var sent: (name: String, idsBefore: Set<SetupKey.ID>)?
    @ObservationIgnored private let keys: SetupKeyStore
    @ObservationIgnored private let groupStore: GroupStore
    @ObservationIgnored private let reads: SessionReads
    @ObservationIgnored private let changes: ConfirmedChanges

    init(hasGroups: Bool, keys: SetupKeyStore, groups: GroupStore, session: ServerSession) {
        self.keys = keys
        groupStore = groups
        self.groups = hasGroups ? SetupKeyGroupsModel.choice(groups.list) : nil
        reads = session.reads
        changes = session.changes
    }

    // MARK: The form

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// A key that works once has no other limit.
    var isLimitOffered: Bool { isReusable }
    private var isUnlimited: Bool { limitText.allSatisfy(\.isWhitespace) }
    /// In the digits of any language. Nil for everything that is no whole number from 1.
    private var limit: Int? {
        let digits = limitText.trimmingCharacters(in: .whitespacesAndNewlines).map(\.wholeNumberValue)
        guard digits.allSatisfy({ $0.map((0...9).contains) == true }) else { return nil }
        return Int(digits.compactMap { $0.map(String.init) }.joined()).flatMap { $0 >= 1 ? $0 : nil }
    }
    var isLimitWrong: Bool { isReusable && !isUnlimited && limit == nil }
    var hasRightDays: Bool { neverExpires || days.map(SetupKeyRepository.days.contains) == true }

    /// Only for a key that somebody who finds it can use again and again.
    var risk: LocalizedStringResource? {
        guard isReusable else { return nil }
        return switch (isUnlimited, neverExpires) {
        case (true, true): LocalizedStringResource("Whoever gets hold of this key can add any number of devices, until you revoke or delete it.", comment: "Warning in the form for a new setup key without a usage limit that never expires.")
        case (true, false): LocalizedStringResource("Whoever gets hold of this key can add any number of devices until it expires.", comment: "Warning in the form for a new setup key without a usage limit.")
        case (false, true): LocalizedStringResource("This key goes on working until it is used up, so whoever finds it later can still add devices.", comment: "Warning in the form for a new setup key with a usage limit that never expires.")
        case (false, false): nil
        }
    }

    var hasChanges: Bool { !name.isEmpty || isReusable || neverExpires || days != Self.defaultDays || !autoGroupIDs.isEmpty || isEphemeral || allowsExtraDNSLabels }
    var canSave: Bool { !isSaving && ending == nil && !trimmedName.isEmpty && !isLimitWrong && hasRightDays }

    // MARK: Saving

    /// Goes through to the end, also when the app locks meanwhile. A key that arrives then is dropped.
    func save() async {
        guard canSave else { return }
        isSaving = true
        problem = nil
        await changes.run(.newSetupKey, isShown: { [reads] in !reads.isOver }) { deadline in
            await send(with: keys.repository.limited(by: deadline))
            return if case .secret? = ending { true } else { false }
        }
        isSaving = false
        switch ending {
        // Not before: whoever locks the app while the list loads has seen the key, and needs no note about it.
        case .secret?: await keys.load()
        case .found?: break
        case nil: attemptCount += 1
        }
    }

    private func send(with repository: SetupKeyRepository) async {
        // A second one is only made if the first attempt came to nothing.
        if saved != .nothing {
            await look()
            guard ending == nil, saved != .unknown else { return }
        }
        groupsWereRefused = false
        let name = trimmedName
        do throws(APIError) {
            // Somebody else can have made one while the form was open.
            sent = (name, Set(try await repository.keys().items.map(\.id)))
        } catch {
            problem = error
            return
        }
        saved = .nothing
        let new = NewSetupKey(
            name: name, isReusable: isReusable, days: neverExpires ? nil : days, usageLimit: isReusable ? limit : nil,
            autoGroupIDs: autoGroupIDs.sorted(), isEphemeral: isEphemeral, allowsExtraDNSLabels: allowsExtraDNSLabels
        )
        do throws(APIError) {
            guard case .created(let (key, text)) = try await repository.create(new) else {
                saved = .unknown
                return await look()
            }
            let shown = ShownSecret(text, kind: .setupKey(name: key.displayName, expiresAt: key.expiresAt))
            // Empties it right away if the app is locked by now.
            reads.watch(shown, as: UnseenSecret(id: key.id, name: key.displayName, kind: shown.kind))
            keys.add(key)
            ending = .secret(shown, key.id)
        } catch {
            problem = error
            guard error == .unexpectedResponse, !autoGroupIDs.isEmpty else { return }
            // A chosen group is gone, or is called All by now.
            groupsWereRefused = true
            groups = await groupStore.load() ? SetupKeyGroupsModel.choice(groupStore.list) : nil
            autoGroupIDs.formIntersection((groups ?? []).map(\.id))
        }
    }

    /// Whether what was sent is on the server. Settles `saved`, or ends the form.
    private func look() async {
        guard let sent else { return }
        guard await keys.load(), let list = keys.list else { return saved = .unknown }
        // Names can come twice, so one from before does not count.
        if let found = list.items.first(where: { $0.name == sent.name && !sent.idsBefore.contains($0.id) }) {
            ending = .found(found)
        } else {
            saved = list.skipped == 0 ? .notThere : .unknown
        }
    }

    // MARK: What is left to say

    static let mayExist = LocalizedStringResource("The setup key may have been created", comment: "Title of a notice. The server did not confirm a new setup key.")

    /// Below `mayExist`, on the page in place of the form.
    static func foundText(_ key: SetupKey, _ rights: SetupKeyRights) -> LocalizedStringResource {
        LocalizedStringResource(paragraphs: [
            LocalizedStringResource("The server did not confirm the new key. “\(key.displayName.withBreakPoints)” is in the list now and may be the one. Carnelian did not get the key itself and cannot fetch it later.", comment: "Below 'The setup key may have been created'. The placeholder is the name of the setup key."),
            rights.deletes
                ? LocalizedStringResource("If nobody else made it, delete it and create a new one.", comment: "Advice about a setup key that the server did not confirm and that nobody has seen.")
                : LocalizedStringResource("If nobody else made it, somebody who may delete setup keys should delete it.", comment: "Advice about a setup key that the server did not confirm and that nobody has seen, if the user of the app may not delete setup keys."),
        ])
    }

    var hasNotice: Bool { problem != nil || saved != .nothing }

    var noticeTitle: LocalizedStringResource {
        switch saved {
        case .nothing: LocalizedStringResource("The setup key was not created", comment: "Error title above the form for a new setup key. The reason follows.")
        case .unknown: Self.mayExist
        case .notThere: LocalizedStringResource("The setup key is not on the server", comment: "Title of a notice in the form for a new setup key. The server did not confirm it, and the list does not have it.")
        }
    }

    var noticeSentences: [LocalizedStringResource] {
        switch saved {
        case .unknown: [LocalizedStringResource("The server did not confirm it, and Carnelian could not find out whether it worked. If you save again, Carnelian checks the list first.", comment: "Notice in the form for a new user or a new setup key.")]
        case .notThere: [LocalizedStringResource("The server did not confirm it, and it is not in the list. You can try again.", comment: "Notice in the form for a new user or a new setup key.")]
        case .nothing where groupsWereRefused: [LocalizedStringResource("Carnelian could not check the chosen groups, so it sent nothing. One of them may be gone. Look at the choice again.", comment: "Reason why a new user, an invite or a setup key was not created.")]
        case .nothing: problem.map { [$0.reasonForInvites.text] } ?? []
        }
    }

    var quote: String? { problem.flatMap { $0.reasonForInvites.quote } }
}

/// The way from the list to a new setup key, and what is left to say above the list.
@Observable final class NewSetupKeySheet {
    var form: NewSetupKeyModel? {
        didSet {
            guard form == nil, let old = oldValue else { return }
            if case .secret(let secret, _)? = old.ending, secret.isPending {
                returning = old
                secret.forgetUnlessBack()
            }
            // Closed before anybody knew. The next whole list ends the notice.
            guard old.ending == nil, old.saved == .unknown else { return }
            unknownSince = keys.completeVersion
            noticeCount += 1
        }
    }
    /// It went with a key that nobody has yet.
    @ObservationIgnored private var returning: NewSetupKeyModel?
    private var unknownSince: Int?
    var mayHaveBeenCreated: Bool { unknownSince == keys.completeVersion }
    private(set) var noticeCount = 0
    private(set) var isPreparing = false

    @ObservationIgnored private let keys: SetupKeyStore
    @ObservationIgnored private let groups: GroupStore

    init(keys: SetupKeyStore, groups: GroupStore) {
        self.keys = keys
        self.groups = groups
    }

    static let mayBeInTheList = LocalizedStringResource("The server did not confirm it, and Carnelian could not find out whether it worked. Load this list again before you try once more.", comment: "Notice above the list of setup keys, after the form for a new one was closed.")

    /// `session` is always the current one of the page, here and below.
    func start(_ session: ServerSession) async {
        guard !isPreparing, form == nil, SetupKeyRights(session).creates else { return }
        isPreparing = true
        defer { isPreparing = false }
        let hasGroups = await groups.load()
        // A page with a key that iOS took away can be back by now, or be about to.
        guard !session.reads.isOver, form == nil, returning == nil else { return }
        form = NewSetupKeyModel(hasGroups: hasGroups, keys: keys, groups: groups, session: session)
    }

    /// Once the sheet is off the screen, whoever took it away.
    func sheetGone() {
        let gone = returning
        returning = nil
        if form == nil, let gone, case .secret(let secret, _)? = gone.ending, secret.comesBack() { form = gone }
    }

    /// Keys whose page went before anybody had them, as long as they are there.
    func unseen(_ session: ServerSession) -> [UnseenSecret] {
        session.reads.unseen.filter { entry in
            if case .setupKey = entry.kind { keys.list?.has(entry.id) != false } else { false }
        }
    }
}
