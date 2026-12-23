import FondationKit
import AppKit
import SwiftUI

/// The thread details card while the right panel is open: it opens under its toolbar button, over the
/// thread, like a popover. Drawn in the window tree (not an NSPopover) so its own menus (branch,
/// editor) still go through `fPopoverHost`.
///
/// Its rows act in place: the card closes only on Esc, a click outside it, or the toolbar button. The
/// pin in its corner keeps it open across clicks outside until unpinned, remembered per window.
struct EnvCardPeek<Card: View>: View {
    @Binding var open: Bool
    let buttonFrame: CGRect
    let hostFrame: CGRect
    /// Closes the card's own menu (editor, branch) if one is open; true when it did. Esc then closes
    /// that menu only, the card stays.
    let closeMenu: () -> Bool
    @ViewBuilder let card: () -> Card
    @SceneStorage("fondation.envCardPinned") private var pinned = false
    @State private var escape = EscapeMonitor()
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if !pinned {
            // Outside the card: a click closes it.
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { open = false }
                .accessibilityHidden(true)
        }
        // Esc through a key monitor, not a `.cancelAction` button: the window holds other cancel buttons
        // (the popover host's), and SwiftUI then sends Esc to only one of them.
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear { escape.install { if !closeMenu() { open = false } } }
            .onDisappear { escape.remove() }
        // Top right corner 7 pt under the button, right edge on its own (the card rises above the top
        // of the content area, never cut by the bar).
        let anchored = buttonFrame != .zero && hostFrame != .zero
        let top = anchored ? buttonFrame.maxY + 7 - hostFrame.minY : 6
        let trailing = anchored ? max(8, hostFrame.maxX - buttonFrame.maxX) : 12
        card()
            .overlay(alignment: .topTrailing) { pin.offset(x: 8, y: -8) }
            .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.16), radius: 18, y: 10)
            .shadow(color: .black.opacity(scheme == .dark ? 0.25 : 0.06), radius: 2, y: 1)
            .padding(.trailing, trailing)
            .offset(y: top)
            .transition(.opacity.combined(with: .offset(y: -4)))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("fd.envcard.peek")
    }

    private var pin: some View {
        Button { pinned.toggle() } label: {
            Image(systemName: pinned ? "pin.fill" : "pin")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(pinned ? FStyle.accentAuto : FStyle.fgMuted(scheme))
                .frame(width: 22, height: 22)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().strokeBorder(FStyle.divider(scheme), lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(pinned ? "Unpin: close on a click outside" : "Pin: keep open")
        .accessibilityLabel(pinned ? "Unpin chat details" : "Pin chat details")
        .accessibilityIdentifier("fd.envcard.pin")
    }
}

/// Esc in the window that was key when the card opened: runs `action` and swallows the key.
@MainActor final class EscapeMonitor {
    private var token: Any?
    /// A shortcut is being recorded: Esc cancels the recording first.
    static var recordingShortcut = false

    /// `passes`: true when Esc belongs to what has the focus (a field with text clears it first).
    func install(passes: @escaping @MainActor () -> Bool = { false }, _ action: @escaping @MainActor () -> Void) {
        remove()
        let window = NSApp.keyWindow
        token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, event.window === window,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty else { return event }
            let taken = MainActor.assumeIsolated { () -> Bool in
                if Self.recordingShortcut || passes() { return false }
                action()
                return true
            }
            return taken ? nil : event
        }
    }

    func remove() {
        if let token { NSEvent.removeMonitor(token) }
        token = nil
    }
}

private struct OneEscape: ViewModifier {
    let action: @MainActor () -> Void
    @State private var monitor = EscapeMonitor()

    func body(content: Content) -> some View {
        content
            .onAppear {
                monitor.install(passes: { !((NSApp.keyWindow?.firstResponder as? NSTextView)?.string ?? "").isEmpty }, action)
            }
            .onDisappear { monitor.remove() }
    }
}

extension View {
    /// One Esc runs `action`, wherever the focus is. A field with text gets the key first.
    func closesWithOneEscape(_ action: @escaping @MainActor () -> Void) -> some View { modifier(OneEscape(action: action)) }
}
