import FondationKit
import SwiftUI

/// Settings > Diffs > "Open pull requests and changes panels proactively" (`Pref.openPanelsProactively`):
/// when a turn of the open thread ends, the right panel shows the thread's pull request, or Changes for
/// an edit of at least 3 files or 50 lines (FondationKit `ProactivePanels`).
struct ProactivePanelOpener: ViewModifier {
    let store: FondationStoreViewModel
    let open: (RightSurface) -> Void
    @AppStorage(Pref.openPanelsProactively) private var enabled = true

    private struct Run: Equatable {
        let threadId: String
        let runId: String?
        let working: Bool
    }

    private var run: Run? {
        guard let t = store.currentPage?.thread else { return nil }
        return Run(threadId: t.id, runId: t.runState.runId, working: t.runState.isWorking)
    }

    func body(content: Content) -> some View {
        content.onChange(of: run) { old, new in
            guard enabled, let old, let new, old.threadId == new.threadId, old.working, !new.working,
                  let runId = old.runId ?? new.runId, let page = store.currentPage else { return }
            let branch = page.thread.branch
            let linked = branch.map { b in store.pullRequests.contains { $0.headRef == b } } ?? false
            let changed = ProactivePanels.changes(of: page.items, runId: runId)
            switch ProactivePanels.panel(hasLinkedPullRequest: linked, files: changed.files, lines: changed.lines) {
            case .pullRequest: open(.pullRequest)
            case .changes: open(.diff)
            case nil: break
            }
        }
    }
}
