import Foundation
import NetBirdKit
import Observation

/// Everything the screens read through one session. A lock and a switch to another server end the session, and then
/// no request goes on and no late answer gets through. Confirmed changes do not belong in here, they may finish.
@Observable final class SessionReads {
    @ObservationIgnored private(set) var isOver = false
    /// The server did not take the login the last time. The session stays open, it could be a mistake of the server.
    private(set) var isRefused = false
    /// Refusals so far.
    @ObservationIgnored private var refusals = 0
    /// Secrets of this session that went without anybody having them.
    private(set) var unseen: [UnseenSecret] = []
    private(set) var unseenCount = 0
    @ObservationIgnored private var tasks: [UUID: () -> Void] = [:]
    @ObservationIgnored private let watchers = NSHashTable<AnyObject>.weakObjects()

    /// Nil if the session has ended. The caller's own cancellation does not count: SwiftUI cancels a pull when the
    /// view is drawn anew, which would look like a lost connection.
    func run<Value: Sendable>(
        _ read: @escaping @Sendable () async throws(APIError) -> Value
    ) async -> Result<Value, APIError>? {
        guard !isOver else { return nil }
        let task = Task { () -> Result<Value, APIError> in
            // The session may have ended while this waited for its turn.
            guard !Task.isCancelled else { return .failure(.unreachable) }
            do throws(APIError) {
                return .success(try await read())
            } catch {
                return .failure(error)
            }
        }
        let id = UUID(), refusalsBefore = refusals
        tasks[id] = { task.cancel() }
        let answer = await task.value
        tasks[id] = nil
        guard !isOver else { return nil }
        switch answer {
        // An answer to a read from before the refusal can come late, and says nothing about the login now.
        case .success: if isRefused, refusals == refusalsBefore { isRefused = false }
        case .failure(.unauthorized): (isRefused, refusals) = (true, refusals + 1)
        case .failure: break
        }
        return answer
    }

    /// Tells the observer when the session ends, by a lock or in any other way, before `end()` returns. At once if it has
    /// ended already.
    func watch(_ observer: any LockObserving) {
        guard !isOver else { return observer.appDidLock() }
        watchers.add(observer)
    }

    /// Comes before anything else that is done with the secret. If it goes and nobody has it, `entry` is what remains.
    func watch(_ secret: ShownSecret, as entry: UnseenSecret) {
        forgetUnseen(entry.id)
        secret.onLoss = { [weak self] wasCopied in
            guard let self, !isOver else { return }
            var entry = entry
            entry.wasCopied = wasCopied
            unseen.append(entry)
            unseenCount += 1
        }
        watch(secret)
    }

    func forgetUnseen(_ id: UnseenSecret.ID) { if unseen.contains(where: { $0.id == id }) { unseen.removeAll { $0.id == id } } }

    func end() {
        isOver = true
        for case let observer as any LockObserving in watchers.allObjects { observer.appDidLock() }
        tasks.values.forEach { $0() }
        tasks = [:]
    }
}
