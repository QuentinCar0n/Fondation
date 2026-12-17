#if os(macOS)
import AppKit
import LocalAuthentication
import OSLog
import SwiftUI

/// Clicks and keys posted by Fondation Computer Helper must never answer a bot's own card: a
/// bot that clicks "Approve" in Fondation's window would approve itself (final review C2).
/// The helper writes its marker into the `eventSourceUserData` field of every event it posts
/// (`EventMarker` in `apple/Tools/FondationComputerHelper`); a card button checks the event that
/// pressed it, or the last mouse or key event when the action runs after that event.
///
/// Remote desktop input carries its own marker (`DesktopInputMarker`): a viewer on an
/// "Allow once" session must not make itself permanent, enrol a device or answer another
/// request either. Every approval and consent control of the Mac app checks this guard.
@MainActor
public enum HelperEventGuard {
    /// "FOND" in ASCII, the same value as the helper's `EventMarker.value`.
    nonisolated public static let marker: Int64 = 0x464F_4E44
    /// "FDSK" in ASCII, the same value as the helper's `DesktopInputMarker.value` (remote desktop).
    nonisolated public static let remoteDesktopMarker: Int64 = 0x4644_534B
    /// Every marker of synthetic input: none of them may answer an approval or a consent.
    nonisolated public static let markers: Set<Int64> = [marker, remoteDesktopMarker]

    private static let log = Logger(subsystem: "com.ultra.fondation.mac", category: "bots")
    private static var monitor: Any?
    /// Whether the last mouse button or key event came from the helper.
    private(set) static var lastInputWasHelper = false

    nonisolated public static func isHelper(userData: Int64?) -> Bool { userData.map(markers.contains) ?? false }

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

    /// For a card, approval or consent control's action: true (and logged) when the helper or a
    /// remote desktop viewer pressed it.
    public static func ignoresCurrentEvent() -> Bool {
        install()
        guard shouldIgnore(current: NSApp?.currentEvent) else { return false }
        log.info("bot_card_helper_event_ignored")
        return true
    }
}

/// The person at the Mac confirms with Touch ID or the login password (LocalAuthentication,
/// `.deviceOwnerAuthentication`) before a lasting grant: "Always allow" for remote desktop, a
/// device approval. A remote desktop viewer or a bot can click, it cannot pass this.
@MainActor
public enum OwnerAuthentication {
    public static func confirm(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return false }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}
public extension Binding where Value == Bool {
    /// A consent switch: a change made by the computer helper or a remote desktop viewer is
    /// dropped (the switch stays as it was).
    @MainActor func ignoringHelperInput() -> Binding<Bool> {
        Binding(get: { wrappedValue }, set: { v in
            guard !HelperEventGuard.ignoresCurrentEvent() else { return }
            wrappedValue = v
        })
    }
}
#endif
