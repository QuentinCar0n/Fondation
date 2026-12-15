import SwiftUI
import FondationKit

/// En-tête de la timeline iOS (copie de FondationMac/Sources/TimelineThreadHeader.swift) : carte T3 "Worktree setup" (worktree du thread) et puce "Background setup".
/// `FONDATION_JUMP_ORDINAL=<n>` charge une fenêtre autour du message n (crée un trou "Load skipped turns").
struct MobileTimelineHeader: View {
    @Bindable var store: FondationStoreViewModel
    let page: TimelinePage
    let onOpenTerminal: () -> Void
    @State private var jumped = false

    /// Instantané réel du démon (worktree_setup.rs), relu tant que la préparation tourne.
    @State private var live: WorktreeSetupSnapshot?
    @State private var summaryOpen = false
    /// T3 MissingWorkspaceCard (MobileThreadWorkspace.swift).
    @State private var workspace: MobileThreadWorkspaceInfo?
    @State private var checkingWorkspace = false
    @State private var workspaceSheet: MobileThreadWorkspaceMode?

    private var snapshot: WorktreeSetupSnapshot? {
        if let live { return live }
        let script = store.shell?.projects.first { $0.id == page.thread.projectId }?.setupScript
        return WorktreeSetupSnapshot.derive(thread: page.thread, setupScript: script,
                                            override: ProcessInfo.processInfo.environment["FONDATION_WORKTREE_SETUP"]
                                                ?? UserDefaults.standard.string(forKey: "FONDATION_WORKTREE_SETUP"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            W4ThreadPRBadge(store: store, threadId: page.thread.id, projectId: page.thread.projectId) // [w4] T3 thread-pr-presentation
            if let w = workspace, !w.exists {
                MobileMissingWorkspaceCard(
                    info: w, checking: checkingWorkspace,
                    canMove: !MobileSubagents.isSubagent(page.thread),
                    // T3 : pousse ThreadWorkspaceFolder (navigateur de dossiers distant), mode "project-directory" ou "directory".
                    onChooseFolder: { MobileScreens.push(.workspaceFolder(threadId: page.thread.id, changeProject: w.changeProject)) },
                    onContinueWithout: { workspaceSheet = .scratch },
                    onCheckAgain: { Task { await checkWorkspace() } })
            }
            if let s = snapshot {
                if s.setupScriptRunning && s.phase == "done" {
                    HStack { Spacer(); BackgroundSetupChip(snapshot: s, onOpenTerminal: onOpenTerminal) }
                }
                if let summary = s.summaryLabel, live != nil {
                    // T3 WorktreeSetupSummaryRow : ligne repliée, l'appui ouvre le détail.
                    Button { summaryOpen.toggle() } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(FondationPalette.diffRed).frame(width: 24)
                            Text(summary).font(.system(size: 13)).foregroundStyle(.secondary)
                            Spacer()
                        }
                        .frame(minHeight: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(summary). Show setup details.")
                }
                if s.summaryLabel == nil || live == nil || summaryOpen {
                    // T3 iOS WorktreeSetupHeaderCard : actions dans la feuille Details (MobileThreadWorktreeSetup.swift).
                    MobileThreadWorktreeSetupCard(
                        snapshot: s,
                        onCancel: s.phase == "running" ? { Task { await store.cancelRun(threadId: page.thread.id) } } : nil,
                        onWorkLocally: s.phase == "running" ? { Task { await store.workLocally(threadId: page.thread.id) } } : nil
                    )
                }
            }
        }
        .task(id: page.thread.id) { await pollLiveSetup() }
        .task(id: "\(page.thread.id)|\(page.thread.projectId)|\(page.thread.worktreePath ?? "")") { await checkWorkspace() }
        .sheet(item: $workspaceSheet) { mode in
            MobileThreadWorkspaceSheet(store: store, thread: page.thread, mode: mode, currentFolder: workspace?.path)
                .presentationDetents([.medium, .large])
        }
        .task(id: page.thread.id) {
            guard !jumped, let raw = ProcessInfo.processInfo.environment["FONDATION_JUMP_ORDINAL"]
                    ?? UserDefaults.standard.string(forKey: "FONDATION_JUMP_ORDINAL"),
                  let ord = UInt64(raw) else { return }
            jumped = true
            await store.loadThreadAround(page.thread.id, ordinal: ord)
        }
    }
}

extension MobileTimelineHeader {
    func checkWorkspace() async {
        checkingWorkspace = true
        workspace = await MobileThreadWorkspaceAPI.fetch(store, threadId: page.thread.id)
        checkingWorkspace = false
        // [ios-threads] T3 ThreadDetailScreen sendBlockedReason "Workspace folder missing".
        if let w = workspace, !w.exists { MobileThreadMissingWorkspaces.shared.ids.insert(page.thread.id) }
        else { MobileThreadMissingWorkspaces.shared.ids.remove(page.thread.id) }
    }

    /// Lit `GET /api/threads/{id}/worktree-setup` ; relit chaque 0,5 s tant que la phase est "running"
    /// (ou tant que le fil attend encore son worktree), puis s'arrête.
    func pollLiveSetup() async {
        let tid = page.thread.id
        let url = store.baseURL.appendingPathComponent("api/threads/\(tid)/worktree-setup")
        var waits = 0
        while !Task.isCancelled {
            var next: WorktreeSetupSnapshot?
            if let (data, resp) = try? await URLSession.shared.data(from: url),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                next = WorktreeSetupSnapshot(json: obj)
            }
            if next != live { live = next }
            let running = next?.phase == "running"
            let pending = next == nil && page.thread.worktreePath == nil && page.items.count <= 3 && waits < 10
            guard running || pending else { return }
            waits += 1
            try? await Task.sleep(for: .milliseconds(500))
        }
    }
}

/// Ligne "Load skipped turns" devant le premier item qui suit un trou de la fenêtre chargée.
struct MobileTimelineGapRow: View {
    @Bindable var store: FondationStoreViewModel
    let block: TimelineBlock
    let items: [TurnItem]
    let threadId: String

    private var firstItem: TurnItem? {
        switch block {
        case .item(let i): i
        case .work(_, let its, _, _): its.first
        case .agents(_, let its): its.first
        }
    }

    var body: some View {
        if let it = firstItem, store.timelineGapItemIds.contains(it.id),
           let idx = items.firstIndex(where: { $0.id == it.id }), idx > 0 {
            let after = items[idx - 1].ordinal
            // T3 iOS ThreadFeedGapControl : bouton secondaire "Load skipped activity" (icône ellipsis).
            MobileFeedHistoryButton(title: "Load skipped activity", loadingTitle: "Loading skipped activity…",
                                    icon: "ellipsis", loading: store.loadingSkippedTurns) {
                Task { await store.loadSkippedTurns(threadId, beforeItemId: it.id, after: after, before: it.ordinal) }
            }
        }
    }
}
