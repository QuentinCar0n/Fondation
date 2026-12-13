import AppKit
import SwiftUI

/// Settings > General > Quit shortcut, comme l'app desktop de T3 :
/// Direct quitte au premier ⌘Q, Hold demande de garder ⌘Q enfoncé (ou deux appuis rapides),
/// Double press demande deux appuis rapides.
enum QuitShortcutPref {
    static let key = "pref.general.confirmQuit"
    static let defaultValue = "hold"
    static let options: [(String, String)] = [("direct", "Direct"), ("hold", "Hold"), ("double-click", "Double press")]
}

@MainActor
final class QuitShortcutGuard {
    static let shared = QuitShortcutGuard()
    private var monitor: Any?
    private var lastPress: Date?
    private var holdTimer: Timer?
    private let holdDuration: TimeInterval = 1.0
    private let doublePressWindow: TimeInterval = 0.6
    /// T3 `mme` : l'aide reste 1 200 ms après le relâchement de ⌘Q.
    private let hintLinger: TimeInterval = 1.2

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    private var mode: String {
        UserDefaults.standard.string(forKey: QuitShortcutPref.key) ?? QuitShortcutPref.defaultValue
    }

    private func isQuitKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return mods.contains(.command) && !mods.contains(.control) && !mods.contains(.option)
            && e.charactersIgnoringModifiers?.lowercased() == "q"
    }

    private func handle(_ e: NSEvent) -> NSEvent? {
        let mode = self.mode
        if mode == "direct" { return e }
        switch e.type {
        case .keyDown where isQuitKey(e):
            if e.isARepeat { return nil }
            let now = Date()
            if let last = lastPress, now.timeIntervalSince(last) < doublePressWindow {
                quit(); return nil
            }
            lastPress = now
            if mode == "hold" {
                // T3 QuitHoldOverlay : "Hold ⌘Q or press twice to quit" pendant l'appui.
                showHUD("hold")
                holdTimer?.invalidate()
                holdTimer = Timer.scheduledTimer(withTimeInterval: holdDuration, repeats: false) { [weak self] _ in
                    Task { @MainActor in self?.quit() }
                }
            } else {
                showHUD("again")
            }
            return nil
        case .keyUp where e.charactersIgnoringModifiers?.lowercased() == "q":
            // T3 : en mode Double press le relâchement cache l'aide ; en mode Hold elle reste 1,2 s.
            if mode == "double-click" { hideHUD() }
            cancelHold()
            return holdTimer == nil ? e : nil
        case .flagsChanged where !e.modifierFlags.contains(.command):
            cancelHold()
            return e
        default:
            return e
        }
    }

    private func cancelHold() {
        guard holdTimer != nil else { return }
        holdTimer?.invalidate(); holdTimer = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + hintLinger) { [weak self] in
            if self?.holdTimer == nil { self?.hideHUD() }
        }
    }

    private func quit() {
        holdTimer?.invalidate(); holdTimer = nil
        hideHUD()
        NSApp.terminate(nil)
    }

    /// Affiche l'aide dans la fenêtre (QuitHoldOverlay, libellés T3) : "hold" ou "again".
    private func showHUD(_ hint: String) {
        QuitGuard.shared.hint = hint
    }

    private func hideHUD() {
        QuitGuard.shared.hint = nil
    }
}
