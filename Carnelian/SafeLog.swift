import os

/// The only place that logs. A StaticString is fixed at compile time, so no name, address or token can get in.
nonisolated enum SafeLog {
    private static let logger = Logger(subsystem: "de.superuser404.Carnelian", category: "app")

    static func event(_ name: StaticString, code: Int? = nil) {
        if let code {
            logger.notice("\(name, privacy: .public) \(code, privacy: .public)")
        } else {
            logger.notice("\(name, privacy: .public)")
        }
    }
}
