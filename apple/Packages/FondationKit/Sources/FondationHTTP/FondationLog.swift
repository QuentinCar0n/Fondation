import Foundation
import os

// Structured client logging (audit REL3 / OPS2).
//
// One `os.Logger` per domain, under the subsystem `com.ultra.fondation`, so Console.app and
// `log stream --predicate 'subsystem == "com.ultra.fondation"'` show why a request, a write or a
// pairing failed instead of a silent `try?`. Every failure also lands, without any detail that
// could identify the user, in a small in-memory ring (`FondationLog.recent`) that Settings >
// Diagnostics > Export diagnostics writes into the zip.
//
// Privacy: the operation name, the error domain and code are public (they say what failed, not
// on what); the error's own description is `.private` (redacted in a sysdiagnose unless the
// device is in developer mode) because it can quote a file name or a server message. Never pass
// thread content, a token or a path under the home folder as an operation name.

/// The domains of client logs. Raw values are the `os.Logger` categories.
public enum LogCategory: String, CaseIterable, Sendable, Codable {
    /// Daemon requests (DaemonClient), WebSockets, the account relay tunnel.
    case network
    /// Background refreshes, outboxes, caches kept in step with the daemon.
    case sync
    /// Client pairing, paired-client tokens, QR and link codes.
    case pairing
    /// Push registration, local notifications, Live Activities.
    case notifications
    /// Cache and settings writes on disk.
    case persistence
    /// Crash and hang reports, export, upload.
    case diagnostics
}

public enum FondationLog {
    public static let subsystem = "com.ultra.fondation"

    private static let loggers: [LogCategory: Logger] = Dictionary(
        uniqueKeysWithValues: LogCategory.allCases.map { ($0, Logger(subsystem: subsystem, category: $0.rawValue)) })

    public static func logger(_ category: LogCategory) -> Logger {
        loggers[category] ?? Logger(subsystem: subsystem, category: category.rawValue)
    }

    public static var network: Logger { logger(.network) }
    public static var sync: Logger { logger(.sync) }
    public static var pairing: Logger { logger(.pairing) }
    public static var notifications: Logger { logger(.notifications) }
    public static var persistence: Logger { logger(.persistence) }
    public static var diagnostics: Logger { logger(.diagnostics) }

    // MARK: Failures

    /// Logs a swallowed error: `.error` level, public operation and error kind, private details.
    /// A cancellation (task cancelled, URL request cancelled) is only a debug line.
    public static func failure(_ category: LogCategory, _ operation: String, _ error: any Error) {
        let kind = errorKind(error)
        let log = logger(category)
        if isCancellation(error) {
            log.debug("\(operation, privacy: .public) cancelled")
            return
        }
        log.error("\(operation, privacy: .public) failed: \(kind, privacy: .public) \(String(describing: error), privacy: .private)")
        ring.append(Entry(date: Date(), category: category, level: .error, operation: operation, detail: kind))
    }

    /// Logs a failure that is not a thrown error (an unexpected HTTP status, a missing field).
    /// `detail` is public: keep it to a status code or a short fixed text.
    public static func problem(_ category: LogCategory, _ operation: String, _ detail: String) {
        logger(category).error("\(operation, privacy: .public): \(detail, privacy: .public)")
        ring.append(Entry(date: Date(), category: category, level: .error, operation: operation, detail: detail))
    }

    /// A notable, non-failing event (a reconnect, a fallback taken). Public text: no user data.
    public static func notice(_ category: LogCategory, _ operation: String, _ detail: String = "") {
        logger(category).notice("\(operation, privacy: .public) \(detail, privacy: .public)")
        ring.append(Entry(date: Date(), category: category, level: .notice, operation: operation, detail: detail))
    }

    /// `try?` that leaves a trace: runs `body`, logs what it throws, returns nil on failure.
    @discardableResult
    public static func attempt<T>(_ category: LogCategory, _ operation: String,
                                  _ body: () throws -> T) -> T? {
        do { return try body() } catch {
            failure(category, operation, error)
            return nil
        }
    }

    /// Async `try?` that leaves a trace. Runs on the caller's actor (`#isolation`), so `body`
    /// may touch the caller's state like the `try?` it replaces.
    @discardableResult
    public static func attempt<T>(_ category: LogCategory, _ operation: String,
                                  isolation: isolated (any Actor)? = #isolation,
                                  _ body: () async throws -> T) async -> T? {
        do { return try await body() } catch {
            failure(category, operation, error)
            return nil
        }
    }

    // MARK: Error description

    /// "NSURLErrorDomain -1004", "NSCocoaErrorDomain 640", "DecodingError.keyNotFound": what kind
    /// of failure, never what it was about.
    public static func errorKind(_ error: any Error) -> String {
        if let e = error as? DecodingError {
            switch e {
            case .keyNotFound: return "DecodingError.keyNotFound"
            case .typeMismatch: return "DecodingError.typeMismatch"
            case .valueNotFound: return "DecodingError.valueNotFound"
            case .dataCorrupted: return "DecodingError.dataCorrupted"
            @unknown default: return "DecodingError"
            }
        }
        if error is EncodingError { return "EncodingError" }
        if error is CancellationError { return "CancellationError" }
        if let e = error as? DaemonRequestError {
            switch e {
            case .unreachable: return "DaemonRequestError.unreachable"
            case .unauthorized: return "DaemonRequestError.unauthorized"
            case .status(let code, _): return "DaemonRequestError.status \(code)"
            }
        }
        let ns = error as NSError
        // Swift errors bridge with the module-qualified type as their domain: keep only the type.
        let domain = ns.domain.split(separator: ".").last.map(String.init) ?? ns.domain
        return "\(domain) \(ns.code)"
    }

    public static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let e = error as? URLError, e.code == .cancelled { return true }
        let ns = error as NSError
        return ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError
    }

    // MARK: Recent entries (for Export diagnostics)

    public enum Level: String, Codable, Sendable { case notice, error }

    /// One logged failure or notice, with nothing that identifies the user.
    public struct Entry: Codable, Sendable, Equatable {
        public let date: Date
        public let category: LogCategory
        public let level: Level
        public let operation: String
        public let detail: String

        public init(date: Date, category: LogCategory, level: Level, operation: String, detail: String) {
            self.date = date
            self.category = category
            self.level = level
            self.operation = operation
            self.detail = detail
        }
    }

    /// Newest last. Bounded: the oldest entries drop once `RecentRing.capacity` is reached.
    public static var recent: [Entry] { ring.snapshot() }

    /// Empties the ring (tests).
    public static func clearRecent() { ring.clear() }

    static let ring = RecentRing(capacity: 300)

    final class RecentRing: @unchecked Sendable {
        let capacity: Int
        private let lock = NSLock()
        /// Guarded by `lock`.
        private var items: [Entry] = []

        init(capacity: Int) { self.capacity = capacity }

        func append(_ e: Entry) {
            lock.withLock {
                items.append(e)
                if items.count > capacity { items.removeFirst(items.count - capacity) }
            }
        }

        func snapshot() -> [Entry] { lock.withLock { items } }
        func clear() { lock.withLock { items.removeAll() } }
    }
}
