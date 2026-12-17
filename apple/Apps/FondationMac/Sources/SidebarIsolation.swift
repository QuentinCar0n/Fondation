import SwiftUI
import Combine

// Sidebar invalidation scopes (UI stability).
//
// `FondationMacRootView` owns one very large `body`. Any `@State` it reads re-evaluates the whole
// window (sidebar, timeline, right panel). The sidebar hover and the sidebar clock used to be such
// `@State`. They now live in the `@Observable` models below, held by the root as `@State` but read
// only inside the small host views of this file: Observation attributes a read to the `body` that is
// running, so a hover or a clock tick re-evaluates the host that shows it, not the root.

/// Sidebar clock: moves threads from Snoozed to "Woke" without any action, refreshes relative times.
/// Ticked by `SidebarListHost`; read at body time only inside the sidebar list and its rows.
@MainActor
@Observable
final class SidebarClockModel {
    var now = Date()
}

/// Hovered sidebar thread row. One tiny observable flag per thread id: a hover change re-evaluates
/// the row that lost the hover and the row that gained it, nothing else.
@MainActor
@Observable
final class SidebarHoverModel {
    @MainActor
    @Observable
    final class Flag {
        var on = false
    }

    @ObservationIgnored private var flags: [String: Flag] = [:]
    @ObservationIgnored private var current: String?

    /// Current hovered thread id. Not observed: body-time readers use `isHovered(_:)`, action-time
    /// readers (menus, hover handlers) only need the current value.
    var hoveredThreadId: String? {
        get { current }
        set {
            guard newValue != current else { return }
            if let old = current { flags[old]?.on = false }
            current = newValue
            if let id = newValue { flag(id).on = true }
        }
    }

    /// Observed read for a row: registers the calling `body` on this thread's flag only.
    func isHovered(_ id: String) -> Bool { flag(id).on }

    /// Binding for `ThreadHoverPreview`, which reads and writes it from its hover handlers.
    var binding: Binding<String?> {
        Binding(get: { self.hoveredThreadId }, set: { self.hoveredThreadId = $0 })
    }

    private func flag(_ id: String) -> Flag {
        if let f = flags[id] { return f }
        let f = Flag()
        flags[id] = f
        return f
    }
}

/// This Mac's name ("MacBook Pro"), read once. `Host.current().localizedName` is a system lookup
/// (CFNetwork) that every sidebar card called on every render: a quarter of a card's build time.
enum MacHostName {
    static let current: String? = Host.current().localizedName
}

/// Open flags of the in-window popovers anchored in `FondationMacRootView` (Projects scope, editor,
/// branch pickers). As root `@State`, opening one re-evaluated the whole window (sidebar rows,
/// timeline, right panel) before the popover could appear. Read only inside `PopoverFlagHost`, a
/// toggle re-evaluates the small host that draws the button and its popover; actions still set them.
@MainActor
@Observable
final class ShellPopoverFlags {
    var scope = false
    var editor = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "editor"
    var newBranch = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "branch"
    var envBranch = false
}

/// Reads one `ShellPopoverFlags` flag in its own `body` and hands `content` a binding to it.
struct PopoverFlagHost<Content: View>: View {
    let flags: ShellPopoverFlags
    let flag: ReferenceWritableKeyPath<ShellPopoverFlags, Bool>
    @ViewBuilder let content: (Binding<Bool>) -> Content

    var body: some View {
        // Observed read: registers this body (only) on the flag.
        let open = flags[keyPath: flag]
        content(Binding(get: { open }, set: { [flags, flag] in flags[keyPath: flag] = $0 }))
    }
}

/// Evaluates `content` in its own `body`, so `@Observable` reads made while building it (hover flag,
/// sidebar clock, composer text) invalidate this host only. Used per sidebar row and for the draft row.
struct IsolatedSubtree<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// Column of the sidebar thread list. Owns the 5 s clock timer and evaluates the list in its own
/// `body`: a tick re-evaluates the list and its rows, not the window.
struct SidebarListHost<Content: View>: View {
    let clock: SidebarClockModel
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { clock.now = $0 }
    }
}
