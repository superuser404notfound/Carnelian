/// Until when a change that the user confirmed may send requests.
///
/// The clock keeps running while the device sleeps. An app that iOS stops in the middle of a change can be continued
/// hours later, and the rest of the change would follow a plan from back then.
public struct WriteDeadline: Sendable {
    private let end: ContinuousClock.Instant?
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(_ end: ContinuousClock.Instant, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.end = end
        self.now = now
    }

    private init() {
        end = nil
        now = { .now }
    }

    public static let none = WriteDeadline()

    public var isOver: Bool { end.map { now() >= $0 } ?? false }
}
