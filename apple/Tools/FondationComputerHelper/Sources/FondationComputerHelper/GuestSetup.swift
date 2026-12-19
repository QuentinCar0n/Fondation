import AppKit
import ApplicationServices
import ComputerHelperCore
import CoreGraphics
import os

/// `guest-setup` (P4): opened by `Install Fondation Guest.command` in a bot's VM, or by opening
/// the guest helper again. The one place the helper asks for its permissions: it registers the
/// login item, shows the system prompts for Accessibility, Screen Recording and Input
/// Monitoring (actions need the takeover tap), and opens a small "Fondation guest" window whose
/// checklist follows them live, with "Connected to Fondation" for the host link. The helper
/// keeps serving in guest mode meanwhile; closing the window changes nothing.
@MainActor
final class GuestSetup: NSObject, NSWindowDelegate {
    static let argument = "guest-setup"
    static let shared = GuestSetup()

    private var window: NSWindow?
    private var timer: Timer?
    private var connected = false
    private var prompted = false
    private var rows: [(box: NSButton, granted: () -> Bool)] = []

    /// The host link went up or down (`GuestClient` `onLink`).
    func setConnected(_ value: Bool) {
        connected = value
        refresh()
    }

    func show(log: Logger) {
        LoginItem.registerIfNeeded(log: log)
        if !prompted {
            prompted = true
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            _ = CGRequestScreenCaptureAccess()
            _ = CGRequestListenEventAccess()
            log.info("helper_guest_setup_prompted")
        }
        if window == nil { window = makeWindow() }
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if timer == nil, window != nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                MainActor.assumeIsolated { GuestSetup.shared.refresh() }
            }
        }
    }

    /// No refresh while the window is closed; showing it again restarts the timer.
    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        for row in rows { row.box.state = row.granted() ? .on : .off }
    }

    private func makeWindow() -> NSWindow {
        rows = [
            (Self.checkbox("Accessibility"), { Permissions.accessibility }),
            (Self.checkbox("Screen Recording"), { Permissions.screenRecording }),
            (Self.checkbox("Input Monitoring"), { Permissions.inputMonitoring }),
            (Self.checkbox("Connected to Fondation"), { GuestSetup.shared.connected }),
        ]
        let intro = NSTextField(
            wrappingLabelWithString:
                "Allow the Fondation helper in System Settings > Privacy & Security. This list updates by itself.")
        let hint = NSTextField(
            wrappingLabelWithString: "If Screen Recording stays unchecked, choose Quit & Reopen when macOS asks.")
        hint.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [intro] + rows.map(\.box) + [hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 200), styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        window.title = "Fondation guest"
        window.contentView = stack
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    private static func checkbox(_ title: String) -> NSButton {
        let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        box.isEnabled = false
        return box
    }
}
