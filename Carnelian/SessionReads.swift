import Foundation
import NetBirdKit

/// Everything the screens read through one session. A lock and a switch to another server end the session, and then
/// no request goes on and no late answer gets through. Confirmed changes do not belong in here, they may finish.
final class SessionReads {
    private(set) var isOver = false
    private var tasks: [UUID: () -> Void] = [:]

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
        let id = UUID()
        tasks[id] = { task.cancel() }
        let answer = await task.value
        tasks[id] = nil
        return isOver ? nil : answer
    }

    func end() {
        isOver = true
        tasks.values.forEach { $0() }
        tasks = [:]
    }
}
