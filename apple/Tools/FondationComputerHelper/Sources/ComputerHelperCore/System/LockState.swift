import CoreGraphics
import Foundation
import Synchronization

/// Whether the GUI session can be driven. Read from `CGSessionCopyCurrentDictionary()`:
/// `CGSSessionScreenIsLocked` true, the session not on the console (another user switched
/// in), login not finished (`kCGSSessionLoginDoneKey` false), or no window server session at
/// all, all mean the screen is not usable. So does a sleeping main display (SPEC 4.3 "en
/// veille": captures come back black and events go nowhere).
public enum LockState {
    static let lockedKey = "CGSSessionScreenIsLocked"
    static let onConsoleKey = "kCGSSessionOnConsoleKey"
    static let loginDoneKey = "kCGSSessionLoginDoneKey"

    public static func isLocked() -> Bool {
        isLocked(session: CGSessionCopyCurrentDictionary() as? [String: Any])
            || CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    static func isLocked(session: [String: Any]?) -> Bool {
        guard let session else { return true }
        if flag(session[onConsoleKey]) == false { return true }
        if flag(session[loginDoneKey]) == false { return true }
        return flag(session[lockedKey]) ?? false
    }

    private static func flag(_ value: Any?) -> Bool? {
        switch value {
        case let b as Bool: return b
        case let n as NSNumber: return n.boolValue
        case let i as Int: return i != 0
        default: return nil
        }
    }
}

/// Reports lock changes: polls `LockState` every second and also on the system's
/// `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked` notifications, so `HelperState`
/// (through `SystemBackend.startMonitoring`) follows the screen within a second. The first
/// poll always reports.
public final class LockMonitor: Sendable {
    private let onChange: @Sendable (Bool) -> Void
    private let last = Mutex<Bool?>(nil)
    private let timer = Mutex<(any DispatchSourceTimer)?>(nil)
    private let observers = Mutex<[any NSObjectProtocol]>([])
    private let queue = DispatchQueue(label: "fondation.helper.lock")

    public init(onChange: @escaping @Sendable (Bool) -> Void) {
        self.onChange = onChange
    }

    public func start(interval: DispatchTimeInterval = .seconds(1)) {
        stop()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: interval)
        source.setEventHandler { [weak self] in self?.poll() }
        timer.withLock { $0 = source }
        source.resume()
        // Observer tokens are created and kept inside the lock (they are not `Sendable`).
        observers.withLock { o in
            let center = DistributedNotificationCenter.default()
            o = ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"].map { name in
                center.addObserver(forName: Notification.Name(name), object: nil, queue: nil) {
                    [weak self] _ in
                    guard let self else { return }
                    self.queue.async { self.poll() }
                }
            }
        }
    }

    public func stop() {
        timer.withLock { t in
            t?.cancel()
            t = nil
        }
        observers.withLock { o in
            for token in o { DistributedNotificationCenter.default().removeObserver(token) }
            o = []
        }
    }

    private func poll() {
        let now = LockState.isLocked()
        let changed = last.withLock { l in
            defer { l = now }
            return l != now
        }
        if changed { onChange(now) }
    }
}
