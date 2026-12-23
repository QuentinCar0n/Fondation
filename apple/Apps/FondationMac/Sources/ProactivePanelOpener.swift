import FondationKit
import SwiftUI

/// The right panel at launch: closed at first, then as the person left it with the panel button, its
/// shortcut or its last tab. Opening it on its own (`ProactivePanelOpener`) is never remembered.
@MainActor
enum RightPanelChoice {
    static let key = "pref.panel.rightOpen"
    /// Chats where the person closed the panel: it does not open on its own there again.
    private static var closedIn: Set<String> = []

    /// A capture that asks for a panel tab (FONDATION_SURFACE, FONDATION_TABS) starts with it open.
    static var atLaunch: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["FONDATION_RIGHT"] == "0" { return false }
        if env["FONDATION_RIGHT"] == "1" || env["FONDATION_SURFACE"] != nil || env["FONDATION_TABS"] != nil
            || env["FONDATION_OPEN_MENU"] == "envcard" { return true }
        return UserDefaults.standard.bool(forKey: key)
    }

    static func record(open: Bool, threadId: String?) {
        UserDefaults.standard.set(open, forKey: key)
        guard let threadId else { return }
        if open { closedIn.remove(threadId) } else { closedIn.insert(threadId) }
    }

    static func closed(in threadId: String) -> Bool { closedIn.contains(threadId) }
}

/// Settings > Diffs > "Open pull requests and changes panels proactively" (`Pref.openPanelsProactively`):
/// the right panel shows Changes at the first file the open chat edits, then, when the turn ends, the
/// chat's pull request, or Changes for an edit of at least 3 files or 50 lines (FondationKit
/// `ProactivePanels`). Never in a chat where the person closed the panel.
struct ProactivePanelOpener: ViewModifier {
    let store: FondationStoreViewModel
    let panelOpen: Bool
    let open: (RightSurface) -> Void
    @AppStorage(Pref.openPanelsProactively) private var enabled = true

    private struct Run: Equatable {
        let threadId: String
        let runId: String?
        let working: Bool
        let editing: Bool
    }

    private var run: Run? {
        guard let page = store.currentPage else { return nil }
        let t = page.thread, working = t.runState.isWorking
        // Read only while it can open the panel: a long turn sends many updates.
        let editing = enabled && working && !panelOpen
            && t.runState.runId.map { ProactivePanels.edits(page.items, runId: $0) } ?? false
        return Run(threadId: t.id, runId: t.runState.runId, working: working, editing: editing)
    }

    func body(content: Content) -> some View {
        content.onChange(of: run) { old, new in
            guard enabled, let old, let new, old.threadId == new.threadId, old.working,
                  !RightPanelChoice.closed(in: new.threadId) else { return }
            if new.working {
                // Same turn, seen before and after its first edit. Closing the panel also turns
                // `editing` on: the chat is in `closedIn` by then.
                if new.editing, !old.editing, old.runId == new.runId, !panelOpen { open(.diff) }
                return
            }
            guard let runId = old.runId ?? new.runId, let page = store.currentPage else { return }
            let branch = page.thread.branch
            let linked = branch.map { b in store.pullRequests.contains { $0.headRef == b } } ?? false
            let changed = ProactivePanels.changes(of: page.items, runId: runId)
            switch ProactivePanels.panel(hasLinkedPullRequest: linked, files: changed.files, lines: changed.lines) {
            case .pullRequest: open(.pullRequest)
            case .changes: open(.diff)
            // A short turn: its first edit and its end came in one update.
            case nil: if changed.files > 0, !panelOpen { open(.diff) }
            }
        }
    }
}
