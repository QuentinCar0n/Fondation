#if os(macOS)
import AppKit
import OSLog

/// Clicks and keys posted by Fondation Computer Helper must never answer a bot's own card: a
/// bot that clicks "Approve" in Fondation's window would approve itself (final review C2).
/// The helper writes its marker into the `eventSourceUserData` field of every event it posts
/// (`EventMarker` in `apple/Tools/FondationComputerHelper`); a card button checks the event that
/// pressed it, or the last mouse or key event when the action runs after that event.
@MainActor
public enum HelperEventGuard {
    /// "FOND" in ASCII, the same value as the helper's `EventMarker.value`.
    nonisolated public static let marker: Int64 = 0x464F_4E44

    private static let log = Logger(subsystem: "com.ultra.fondation.mac", category: "bots")
    private static var monitor: Any?
    /// Whether the last mouse button or key event came from the helper.
    private(set) static var lastInputWasHelper = false

    nonisolated public static func isHelper(userData: Int64?) -> Bool { userData == marker }

    nonisolated public static func isHelper(_ event: NSEvent?) -> Bool {
        isHelper(userData: event?.cgEvent?.getIntegerValueField(.eventSourceUserData))
    }

    static let inputTypes: [NSEvent.EventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                                   .otherMouseDown, .otherMouseUp, .keyDown, .keyUp]

    /// Watches the app's mouse and key events (local monitor, no permission). Idempotent.
    public static func install() {
        guard monitor == nil else { return }
        let mask = inputTypes.reduce(into: NSEvent.EventTypeMask()) { $0.insert(NSEvent.EventTypeMask(type: $1)) }
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated { HelperEventGuard.record(event) }
            return event
        }
    }

    static func record(_ event: NSEvent) {
        lastInputWasHelper = isHelper(event)
    }

    /// True when the action should be dropped: the event being handled is the helper's, or,
    /// when no mouse or key event is being handled, the last one was.
    static func shouldIgnore(current: NSEvent?) -> Bool {
        if let current, inputTypes.contains(current.type) { return isHelper(current) }
        return lastInputWasHelper
    }

    /// For a card button's action: true (and logged) when the helper pressed it.
    public static func ignoresCurrentEvent() -> Bool {
        guard shouldIgnore(current: NSApp?.currentEvent) else { return false }
        log.info("bot_card_helper_event_ignored")
        return true
    }
}
#endif
