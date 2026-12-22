import AppKit
import FondationKit
import SwiftUI

// ── Bannières de thread (ThreadActivityBanners, ThreadErrorBanner, useSystemComposerBanners) ──

/// Bannière au-dessus du composer : icône, texte, actions à droite.
/// Bannière de reconnexion : petite capsule centrée (StatusCapsule, FondationKit, la même que sur
/// l'iPhone), "Retry" en ligne.
struct ReconnectLine: View {
    let machine: String
    let detail: String?
    let onRetry: () -> Void

    var body: some View {
        StatusCapsule(tone: .progress, title: "\(machine) is reconnecting…", actionTitle: "Retry", action: onRetry)
            .help(detail ?? "")
            .accessibilityLabel("\(machine) is reconnecting")
            .accessibilityIdentifier("fd.connection.banner")
            .frame(maxWidth: .infinity)
    }
}

/// E2E bench (scripts/e2e-user/CONTRACT.md): run state of the open thread as an accessibility
/// element with no pixels (the visible indicator only exists while a run works).
struct E2EThreadStatusMarker: View {
    let kind: String

    var body: some View {
        // A Text, not Color.clear: SwiftUI on macOS drops accessibilityValue on a shape (AXUnknown,
        // no AXValue); a static text exposes its string as AXValue.
        Text(kind)
            .font(.system(size: 1))
            .foregroundStyle(.clear)
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityIdentifier("fd.thread.status")
    }
}

struct ShellBanner: View {
    @Environment(\.colorScheme) private var scheme
    enum Tone { case neutral, warning, error }
    let tone: Tone
    let icon: String
    let title: String
    var detail: String? = nil
    /// Détail long repliable.
    var expandableDetail: String? = nil
    var actions: [(String, () -> Void)] = []
    /// Accessibility ids of the actions, by position (missing ones get none).
    var actionIds: [String] = []
    var onDismiss: (() -> Void)? = nil
    var dismissLabel = "Dismiss"
    /// Texte discret avant les actions.
    var trailingText: String? = nil
    /// Infobulle du titre.
    var help: String? = nil

    private var iconView: some View {
        Image(systemName: icon).font(.system(size: 12)).foregroundStyle(tint).frame(width: 16)
    }

    /// Titre en entier dans la mesure ; le détail (repliable ou non) s'adapte à la largeur restante.
    private func texts(titleLines: Int) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.textStrong(scheme)).lineLimit(titleLines)
                .fixedSize(horizontal: titleLines == 1, vertical: false)
                .help(help ?? "")
            VStack(alignment: .leading, spacing: 1) {
                if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(2) }
                if let expandableDetail {
                    ExpandableErrorText(text: expandableDetail, collapsedText: ThreadErrorMessage.collapsed(expandableDetail))
                }
            }
            .frame(minWidth: 0, idealWidth: 120, maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var trailing: some View {
        if let trailingText {
            Text(trailingText).font(.system(size: 12)).monospacedDigit().foregroundStyle(FStyle.fgMuted(scheme))
        }
        ForEach(Array(actions.enumerated()), id: \.offset) { i, a in
            Button(action: a.1) {
                Text(a.0).font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.fg(scheme)).lineLimit(1).fixedSize()
                    .padding(.horizontal, 9).frame(height: 24)
                    .background(FStyle.pill(scheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(a.0)
            .accessibilityIdentifier(actionIds.indices.contains(i) ? actionIds[i] : "")
        }
    }

    @ViewBuilder private var dismissButton: some View {
        if let onDismiss {
            Button(action: onDismiss) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(dismissLabel).accessibilityLabel(dismissLabel)
        }
    }

    private var tint: Color {
        switch tone {
        case .neutral: return FStyle.working
        case .warning: return FondationPalette.amber
        case .error: return FStyle.removed
        }
    }

    var body: some View {
        // Une ligne quand titre et actions tiennent ; sinon les actions passent sous le texte
        // (colonne étroite) au lieu de tronquer le titre ou les libellés des boutons.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 8) {
                iconView
                texts(titleLines: 1)
                Spacer(minLength: 8)
                trailing
                dismissButton
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    iconView.padding(.top, 2)
                    texts(titleLines: 2)
                    Spacer(minLength: 4)
                    dismissButton
                }
                if trailingText != nil || !actions.isEmpty {
                    HStack(spacing: 6) { trailing }.padding(.leading, 24)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        // Fond opaque sous la teinte : les bannières flottent au-dessus du fil, qui défile dessous.
        // Une teinte seule (8 %) laissait le texte des messages transparaître sous le titre.
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(FStyle.canvas(scheme))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.08)))
        }
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.25), lineWidth: 1))
    }
}

/// État des bannières écartées (par clé : run, version, branche).
@MainActor
@Observable
final class ShellBannerState {
    var dismissed: Set<String> = []
    /// Arrêt demandé (⌘. / Stop) : si le tour tourne encore 8 s plus tard, "Agent not responding to Stop".
    var stopRequestedAt: [String: Date] = [:]
    /// Force stop en cours (bouton "Force stopping...").
    var forceStopping: Set<String> = []
    /// Restauration de branche en cours (bouton "Restoring...").
    var restoringBranch: Set<String> = []
    /// Branche connue au début du thread (avis de changement de branche).
    var threadBranch: [String: String] = [:]
    var tick = Date()
}

/// Toutes les bannières d'un thread ouvert, dans l'ordre (système, activité, erreur).
struct ThreadBannerStack: View {
    @Bindable var store: FondationStoreViewModel
    @Bindable var state: ShellBannerState
    let children: [ThreadSummary]
    let onOpenItem: (String) -> Void
    let onOpenThread: (ThreadSummary) -> Void
    let onOpenSettings: (SettingsPage) -> Void
    @State private var confirmBranch: (threadId: String, branch: String)?

    /// Version de protocole attendue par cette app.
    static let protocolVersion: UInt16 = 2

    var body: some View {
        let t = store.selectedThread
        // [notices] One banner visible at a time, "+N more" unfolds the rest (NoticeStackLimit);
        // the most important shows first. NoticeCenter's banners (other threads) join the stack.
        // #12: sub-agents' questions and approvals sit above it, never folded under "+N more"
        // (CoordinatorChildRequests.swift).
        VStack(spacing: 6) {
        if let t { MacChildRequestsInline(store: store, threadId: t.id) }
        NoticeStackLimit(spacing: 6) {
            systemBanners.noticeStackPriority(1)
            NoticeBannerHost(placement: .embedded)
            if let t {
                lifecycleBanner(t)
                delegatedBanner(t)
                MacMissingWorkspaceCard(store: store, thread: t).noticeStackPriority(1) // ThreadGoalMergeWorkspace.swift
                activityBanners(t)
                MacThreadGoalBanner(store: store, thread: t) // ThreadGoalMergeWorkspace.swift
                usageLimitBanner(t).noticeStackPriority(2)
                sendFailureBanner(t).noticeStackPriority(3)
                errorBanner(t).noticeStackPriority(2)
            }
        }
        }
        .noticeComposerAnchor()
        // Avec des changements non commités, "Switch to <branche>?" avant de restaurer.
        .confirmationDialog("Switch to \(confirmBranch?.branch ?? "")?", isPresented: Binding(get: { confirmBranch != nil }, set: { if !$0 { confirmBranch = nil } }), titleVisibility: .visible) {
            Button("Switch branch") { if let c = confirmBranch { restoreBranch(c.threadId, c.branch) }; confirmBranch = nil }
            Button("Cancel", role: .cancel) { confirmBranch = nil }
        } message: { Text("You have uncommitted changes. They'll carry over to the other branch, or block the switch if they conflict.") }
        // The clock only runs while a banner shows a time: before, a 1 s timer redrew this stack
        // for every open thread, even with no banner.
        .task(id: clockPeriod(store.selectedThread)) {
            guard let every = clockPeriod(store.selectedThread) else { return }
            state.tick = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(every))
                state.tick = Date()
            }
        }
    }

    /// Seconds between redraws of the time-dependent banners (snooze countdown, Stop timeout,
    /// usage limit reset, "Settled <time>"); nil when none can show.
    private func clockPeriod(_ t: ThreadSummary?) -> Int? {
        guard let t else { return nil }
        if t.snoozedUntilMs != nil || state.stopRequestedAt[t.id] != nil || t.runState.isPausedLimit { return 1 }
        return t.settledAtMs != nil ? 30 : nil
    }

    @ViewBuilder private var systemBanners: some View {
        let env = store.shell?.environment
        if !store.isConnected || ProcessInfo.processInfo.environment["FONDATION_BANNER"] == "offline" {
            // Une ligne fine, après 3 s de coupure seulement ; retirée dès que la connexion revient.
            AfterDisconnectDelay(delay: ProcessInfo.processInfo.environment["FONDATION_BANNER"] == "offline" ? 0 : 3,
                                 transition: .statusCapsule) {
                ReconnectLine(machine: env?.name ?? "This Mac", detail: store.lastError) { store.reconnect(to: store.baseURL) }
            }
        }
        if let env, (env.protocolVersion != Self.protocolVersion || ProcessInfo.processInfo.environment["FONDATION_BANNER"] == "version"),
           !state.dismissed.contains("version:\(env.daemonVersion)") {
            ShellBanner(tone: .warning, icon: "arrow.triangle.2.circlepath",
                        title: "\(env.name) runs a different version",
                        detail: "Server \(env.daemonVersion) (protocol \(env.protocolVersion)), this app expects protocol \(Self.protocolVersion).",
                        actions: [("Update all", { onOpenSettings(.providers) }),
                                  ("Disconnect server", { store.stopSync() }),
                                  ("Retry", { Task { await store.refreshShell() } })],
                        onDismiss: { state.dismissed.insert("version:\(env.daemonVersion)") }, dismissLabel: "Dismiss update notice")
        }
    }

    /// Bannière de cycle de vie : "Snoozed, X left" + Wake now, "Settled <time>" + Un-settle, "Woke from snooze" + Dismiss.
    @ViewBuilder private func lifecycleBanner(_ t: ThreadSummary) -> some View {
        let now = Int64(state.tick.timeIntervalSince1970 * 1000)
        if let until = t.snoozedUntilMs, until > now {
            let far = until >= Int64(SidebarAPI.indefinitely.timeIntervalSince1970 * 1000)
            ShellBanner(tone: .neutral, icon: "clock",
                        title: far ? "Snoozed" : "Snoozed, \(Self.remaining(until - now)) left",
                        actions: [("Wake now", { Task { await SidebarAPI.snooze(store.baseURL, t.id, until: nil); await store.refreshShell() } })])
        } else if let at = t.settledAtMs {
            ShellBanner(tone: .neutral, icon: "checkmark.circle", title: "Settled \(FStyle.relative(at))",
                        actions: [("Un-settle", { Task { await store.settleThread(t.id, settled: false); await store.refreshShell() } })])
        } else if let until = t.snoozedUntilMs, until <= now {
            ShellBanner(tone: .neutral, icon: "alarm", title: "Woke from snooze",
                        actions: [("Dismiss", { Task { await SidebarAPI.snooze(store.baseURL, t.id, until: nil); await store.refreshShell() } })])
        }
    }

    /// Thread délégué par l'agent d'une autre machine (`link_origin == "delegate-remote"`,
    /// thread_remote_agents.rs). Son thread parent vit sur cette machine-là, que le démon ne nomme pas.
    @ViewBuilder private func delegatedBanner(_ t: ThreadSummary) -> some View {
        if t.linkOrigin == "delegate-remote", !state.dismissed.contains("delegated:\(t.id)") {
            ShellBanner(tone: .neutral, icon: "arrow.turn.down.right", title: "Delegated thread",
                        detail: "Delegated from another machine. Connect to it to open the parent thread.",
                        actions: [("Open Environments", { onOpenSettings(.environments) })],
                        onDismiss: { state.dismissed.insert("delegated:\(t.id)") }, dismissLabel: "Dismiss")
        }
    }

    /// Temps restant compact : "3d", "2h 5m", "12m", "<1m".
    static func remaining(_ ms: Int64) -> String {
        let m = ms / 60_000
        if m < 1 { return "<1m" }
        if m < 60 { return "\(m)m" }
        let h = m / 60
        if h < 24 { return m % 60 == 0 ? "\(h)h" : "\(h)h \(m % 60)m" }
        return "\(h / 24)d"
    }

    private func restoreBranch(_ tid: String, _ branch: String) {
        guard let pid = store.activeProject?.id else { return }
        state.restoringBranch.insert(tid)
        Task { await store.switchBranch(projectId: pid, name: branch); state.restoringBranch.remove(tid) }
    }

    @ViewBuilder private func activityBanners(_ t: ThreadSummary) -> some View {
        // "Stopping" (temps écoulé) puis, sans réponse 8 s après la demande, "Agent not responding to Stop" + Force stop.
        // FONDATION_STOP_UNRESPONSIVE=1 (preuve) : le démon marque le run annulé dès Stop ; on garde la bannière
        // pour un agent qui ignore SIGTERM afin d'exercer le vrai Force stop.
        if let at = state.stopRequestedAt[t.id],
           t.runState.isWorking || ProcessInfo.processInfo.environment["FONDATION_STOP_UNRESPONSIVE"] == "1" {
            let elapsed = max(1, Int(state.tick.timeIntervalSince(at)))
            if elapsed > 8 {
                let busy = state.forceStopping.contains(t.id)
                ShellBanner(tone: .warning, icon: "exclamationmark.triangle", title: "Agent not responding to Stop",
                            detail: "It may be short on memory. Force stop kills its processes.",
                            actions: [(busy ? "Force stopping..." : "Force stop", {
                                guard !busy else { return }
                                state.forceStopping.insert(t.id)
                                Task {
                                    if !(await store.forceStop(threadId: t.id)) {
                                        ToastCenter.shared.show(.error, "Could not force stop", description: "The agent's processes could not be stopped.")
                                    }
                                    state.forceStopping.remove(t.id); state.stopRequestedAt[t.id] = nil
                                }
                            })],
                            trailingText: "\(elapsed)s")
            } else {
                ShellBanner(tone: .neutral, icon: "stop.circle", title: "Stopping", trailingText: "\(elapsed)s")
            }
        }
        // "Branch changed from <branche du thread>", infobulle "This thread last ran on X. Sending will continue on Y.",
        // action "Restore branch" / "Restoring..." (bascule directe), croix "Dismiss branch change notice".
        // Seulement sur un vrai changement : branche du thread connue et extraite localement, statut et
        // branches chargés pour ce projet, ni worktree propre, ni chat sans projet, ni HEAD détachée.
        if let notice = BranchChangeNotice.evaluate(
            threadProjectId: t.projectId, threadBranch: t.branch, threadWorktreePath: t.worktreePath,
            status: store.gitStatus, statusProjectId: store.gitStatusProjectId,
            refs: store.gitRefs, refsProjectId: store.gitRefsProjectId),
           !state.dismissed.contains("branch:\(t.id):\(notice.from):\(notice.to)"),
           !BranchChangeNotice.DismissalStore().isDismissed(threadId: t.id, notice: notice) {
            let start = notice.from, now = notice.to
            let restoring = state.restoringBranch.contains(t.id)
            ShellBanner(tone: .neutral, icon: "arrow.triangle.branch", title: "Branch changed from \(start)",
                        actions: [(restoring ? "Restoring..." : "Restore branch", {
                            guard !restoring else { return }
                            if (store.gitStatus?.dirtyFiles ?? 0) > 0 { confirmBranch = (t.id, start) } else { restoreBranch(t.id, start) }
                        })],
                        onDismiss: {
                            BranchChangeNotice.DismissalStore().dismiss(threadId: t.id, notice: notice)
                            state.dismissed.insert("branch:\(t.id):\(start):\(now)")
                        },
                        dismissLabel: "Dismiss branch change notice",
                        help: "This thread last ran on \(start). Sending will continue on \(now).")
        }
        // Pas de bannière pour l'approbation ou la question du thread lui-même
        // (rangée de la timeline et tiroir du composer) ; seulement pour les fils enfants, ci-dessous.
        // "Subagent waiting" (ou "Side chat waiting" si tous sont des side chats), titres listés,
        // action "Open approval" / "Open question" sur le premier.
        // A request answered inline above the composer (#12) needs no banner: the banner is the fallback.
        let waiting = children.filter { ($0.pendingApprovals > 0 || $0.runState.isAwaitingInput)
            && !ChildRequestsInline.shared.isShown($0.id, in: t.id) }
        if !t.runState.isAwaitingInput, let child = waiting.first {
            ShellBanner(tone: .neutral, icon: child.pendingApprovals > 0 ? "shield.lefthalf.filled" : "questionmark.bubble",
                        title: waiting.allSatisfy { $0.isSideChat == true } ? "Side chat waiting" : "Subagent waiting",
                        detail: waiting.map(\.title).joined(separator: ", "),
                        actions: [(child.pendingApprovals > 0 ? "Open approval" : "Open question", { onOpenThread(child) })])
        }
    }

    /// Bannière "Usage limit reached" : Resume at reset / Cancel auto-resume / Resume now,
    /// puis Snooze until reset / Wake now. Description : "Resets …", "Resumes …" ou "Reset …".
    @ViewBuilder private func usageLimitBanner(_ t: ThreadSummary) -> some View {
        if t.runState.isPausedLimit {
            let now = Int64(state.tick.timeIntervalSince1970 * 1000)
            let others = continueOptions(t)
            ShellBanner(tone: .warning, icon: "gauge.with.dots.needle.100percent", title: "Usage limit reached",
                        detail: usageLimitDetail(t, now: now),
                        actions: others.map { a -> (String, () -> Void) in ("Continue with \(a.label)", { continueWith(t.id, a) }) } + usageLimitActions(t, now: now),
                        actionIds: others.map { "fd.limit.continueWith.\($0.id)" })
                // Accounts added since launch (another device, Settings) are offered too.
                .task(id: t.id) { await store.refreshProviderAccounts() }
        }
    }

    private func usageLimitDetail(_ t: ThreadSummary, now: Int64) -> String {
        guard let reset = t.runState.resetAtMs else { return "Reset time unavailable; retry manually" }
        let when = Self.resetTime(Date(timeIntervalSince1970: Double(reset) / 1000))
        if reset <= now { return "Reset \(when)" }
        return t.runState.autoResume == true ? "Resumes \(when)" : "Resets \(when)"
    }

    private func usageLimitActions(_ t: ThreadSummary, now: Int64) -> [(String, () -> Void)] {
        let tid = t.id
        let reset = t.runState.resetAtMs
        let passed = reset.map { $0 <= now } ?? true
        var actions: [(String, () -> Void)] = []
        if t.runState.autoResume == true && !passed {
            actions.append(("Cancel auto-resume", { setAutoResume(tid, false) }))
        } else if passed {
            actions.append(("Resume now", { Task { @MainActor in await store.sendTurn(text: "Continue", threadId: tid) } }))
        } else {
            actions.append(("Resume at reset", { setAutoResume(tid, true) }))
        }
        if !passed, let reset {
            if (t.snoozedUntilMs ?? 0) > now {
                actions.append(("Wake now", { Task { @MainActor in await SidebarAPI.snooze(store.baseURL, tid, until: nil); await store.refreshShell() } }))
            } else {
                let until = Date(timeIntervalSince1970: Double(reset) / 1000)
                actions.append(("Snooze until reset", { Task { @MainActor in await SidebarAPI.snooze(store.baseURL, tid, until: until); await store.refreshShell() } }))
            }
        }
        return actions
    }

    /// Other accounts of the thread's provider, unless the limit setting is "Wait".
    private func continueOptions(_ t: ThreadSummary) -> [ProviderAccount] {
        guard ContinueOptions.showsOffers(limitAction: store.settings?.limitAction ?? "offer") else { return [] }
        return ContinueOptions.accounts(threadInstance: t.providerInstanceId, accounts: store.providerAccounts, now: state.tick)
    }

    private func continueWith(_ id: String, _ a: ProviderAccount) {
        Task { @MainActor in
            do {
                try await store.continueThread(threadId: id, accountId: a.id)
                await store.refreshShell()
            } catch {
                ToastCenter.shared.show(.error, "Could not continue with \(a.label)")
            }
        }
    }

    private func setAutoResume(_ id: String, _ on: Bool) {
        Task { @MainActor in
            let ok = await store.setAutoResume(threadId: id, on)
            if !ok { ToastCenter.shared.show(.error, "Could not change auto-resume") }
        }
    }

    /// "at 3:45 PM" aujourd'hui, sinon "Dec 13 at 3:45 PM".
    static func resetTime(_ d: Date) -> String {
        let time = TimestampFormat.current.time(d)
        if Calendar.current.isDateInToday(d) { return "at \(time)" }
        return "\(d.formatted(.dateTime.month(.abbreviated).day())) at \(time)"
    }

    /// Refus ou perte de connexion à l'envoi (`sendTurnFailure`, remis à nil au prochain envoi).
    /// Sans connexion, ou tant qu'une demande attend une réponse, "Try replying after …".
    @ViewBuilder private func sendFailureBanner(_ t: ThreadSummary) -> some View {
        if let failure = store.sendTurnFailure {
            let status = store.lastSendTurnStatus
            let blocked = status == 0 || status >= 500 || !store.isConnected || t.runState.isAwaitingInput || t.pendingApprovals > 0
            ShellBanner(tone: .error, icon: "exclamationmark.bubble", title: "Message not sent",
                        detail: blocked ? "Try replying after the connection or pending input is resolved." : nil,
                        expandableDetail: failure.hasPrefix("Message not sent.") ? nil : failure,
                        onDismiss: { store.sendTurnFailure = nil }, dismissLabel: "Dismiss")
        }
    }

    @ViewBuilder private func errorBanner(_ t: ThreadSummary) -> some View {
        let key = "error:\(t.id):\(t.runState.runId ?? "")"
        // L'erreur du run est déjà une ligne du fil (élément `error`) : pas de second bandeau au-dessus du composer.
        if t.runState.kind == "failed", !state.dismissed.contains(key), !Self.errorShownInTimeline(store.currentPage, thread: t) {
            let msg = t.runState.message ?? "The run failed."
            // "Copy request for admin" seulement pour la limite de l'espace de travail
            // (partage du forfait ChatGPT) ; sinon le texte de l'erreur et la croix.
            let workspaceLimit = Self.isWorkspaceLimit(t.runState.code, msg)
            // Human title from the daemon's code ([THR-2]); the raw text stays under "Show full error".
            let agent = store.providers.first { $0.instanceId == t.providerInstanceId }?.label
            ShellBanner(tone: .error, icon: "exclamationmark.triangle", title: HumanErrors.title(code: t.runState.code, agent: agent), expandableDetail: msg,
                        actions: workspaceLimit ? [("Copy request for admin", {
                            let req = "Please check Fondation on \(store.shell?.environment.name ?? "this Mac"): thread \(t.id) failed with \"\(msg)\"."
                            if shellCopy(req, what: "the request") {
                                ToastCenter.shared.show(.success, "Request copied", description: "Send it to your workspace admin.")
                            }
                        })] : [],
                        onDismiss: { state.dismissed.insert(key) }, dismissLabel: "Dismiss error")
        }
    }

    /// Le fil chargé contient-il déjà la ligne d'erreur de ce run ?
    static func errorShownInTimeline(_ page: TimelinePage?, thread t: ThreadSummary) -> Bool {
        guard let page, page.thread.id == t.id, let run = t.runState.runId else { return false }
        return page.items.contains { $0.runId == run && $0.kind.type == "error" }
    }

    /// Limite d'usage de l'espace de travail.
    static func isWorkspaceLimit(_ code: String?, _ message: String) -> Bool {
        code == "subscription_sharing_usage_limit_exceeded" || message.localizedCaseInsensitiveContains("workspace's limit")
    }
}

/// "Thread unavailable" : le thread n'existe pas ou son environnement est absent.
struct ThreadUnavailableView: View {
    @Environment(\.colorScheme) private var scheme
    let onOpenEnvironments: () -> Void
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "bubble.left.and.exclamationmark.bubble.right").font(.system(size: 26)).foregroundStyle(FStyle.fgMuted(scheme))
            Text("Thread unavailable").font(.system(size: 16, weight: .semibold)).foregroundStyle(FStyle.textStrong(scheme))
            Text("This thread is on an environment this app is not connected to.")
                .font(.system(size: 13)).foregroundStyle(FStyle.fgMuted(scheme)).multilineTextAlignment(.center)
            SidebarDialogButton(title: "Open Environments", primary: true, action: onOpenEnvironments)
        }
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// ── Dialogue "Move to project…" (ThreadWorkspaceDialog) ──

struct MoveThreadDialog: View {
    @Environment(\.colorScheme) private var scheme
    let thread: ThreadSummary
    let projects: [Project]
    let onMove: (String) -> Void
    let onChooseFolder: () -> Void
    let onContinueWithout: () -> Void
    let onCheckAgain: () -> Void
    let onClose: () -> Void
    @State private var query = ""
    @State private var selected: String?
    @FocusState private var focused: Bool

    var body: some View {
        let list = projects.filter { $0.id != thread.projectId && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
        SidebarDialog(title: "Move thread to project", subtitle: "\"\(thread.title)\" keeps its history and runs in the new project's folder.", onClose: onClose) {
            TextField("Search projects...", text: $query)
                .textFieldStyle(.plain).font(.system(size: 14))
                .padding(.horizontal, 10).frame(height: 32)
                .background(FStyle.fieldBg(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(focused ? FStyle.focusRing(scheme) : FStyle.fieldBorder(scheme)))
                .focused($focused)
                .accessibilityLabel("Search projects")
            VStack(spacing: 0) {
                if list.isEmpty {
                    Text(query.isEmpty ? "No other projects." : "No matching projects.").font(.system(size: 13)).foregroundStyle(FStyle.fgMuted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                ForEach(list) { p in
                    Button { selected = p.id } label: {
                        HStack(spacing: 8) {
                            FProjectBadge(name: p.name, size: 16)
                            Text(p.name).font(.system(size: 14)).foregroundStyle(FStyle.fg(scheme))
                            Text(p.rootPath).font(.system(size: 11)).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1).truncationMode(.head)
                            Spacer()
                            if selected == p.id { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(FStyle.fg(scheme)) }
                        }
                        .padding(.horizontal, 8).frame(height: 32)
                        .background(selected == p.id ? FStyle.fg(scheme).opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(p.name)
                }
            }
            .frame(maxHeight: 220)
            HStack(spacing: 6) {
                Button("Choose folder", action: onChooseFolder).buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.fg(scheme))
                Button("Continue without project", action: onContinueWithout).buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme))
                Button("Check again", action: onCheckAgain).buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme))
                Spacer()
                SidebarDialogButton(title: "Cancel", action: onClose)
                SidebarDialogButton(title: "Move thread", primary: true) { if let s = selected { onMove(s) } }
                    .disabled(selected == nil).opacity(selected == nil ? 0.5 : 1)
            }
        }
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}

// ── Dialogue "Continue on another machine…" (ThreadHandoffDialog) ──

struct ContinueElsewhereDialog: View {
    @Environment(\.colorScheme) private var scheme
    let thread: ThreadSummary
    let machines: [PeerLink]
    let onMove: (PeerLink, Bool) -> Void
    let onLinkMachine: () -> Void
    let onClose: () -> Void
    @State private var selected: String?

    var body: some View {
        SidebarDialog(title: "Move thread to another machine", subtitle: "The conversation continues on the machine you pick.", onClose: onClose) {
            if machines.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("This machine has no linked machines.").font(.system(size: 13)).foregroundStyle(FStyle.fgMuted(scheme))
                        Button("Link one in Settings", action: onLinkMachine).buttonStyle(.plain)
                            .font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.fg(scheme))
                    }
                    Text("Link another machine running Fondation, such as a VPS, so agents here can launch and drive threads there.")
                        .font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme)).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Picker("Machine", selection: $selected) {
                    Text("Choose a machine").tag(String?.none)
                    ForEach(machines) { m in Text(Self.machineLabel(m)).tag(Optional(m.environmentId)) }
                }
                .labelsHidden()
                if let m = machines.first(where: { $0.environmentId == selected }), m.status != "connected" {
                    Text(m.status == "paired" ? "Waiting for the machine to connect" : "Environment unavailable")
                        .font(.system(size: 12)).foregroundStyle(FondationPalette.amber)
                }
            }
            HStack {
                Spacer()
                SidebarDialogButton(title: "Cancel", action: onClose)
                if let m = machines.first(where: { $0.environmentId == selected }) {
                    SidebarDialogButton(title: "Add project and move") { onMove(m, true) }
                    SidebarDialogButton(title: "Move thread", primary: true) { onMove(m, false) }
                }
            }
        }
    }
}

extension ContinueElsewhereDialog {
    /// Statut d'un lien (peer_link_map.rs) : "connected" (relié), "paired" (appairé, pas encore relié), sinon hors ligne.
    static func machineLabel(_ m: PeerLink) -> String {
        switch m.status {
        case "connected": return m.name
        case "paired": return "\(m.name) · Waiting for the machine to connect"
        default: return "\(m.name) · Environment unavailable"
        }
    }
}

// ── Pied de sidebar : santé et mises à jour (remplace le point d'état) ──

@MainActor
@Observable
final class HostHealth {
    static let shared = HostHealth()
    /// Pression mémoire de la machine (DispatchSource), ou simulée par FONDATION_HOST_PRESSURE=1.
    var pressure = ProcessInfo.processInfo.environment["FONDATION_HOST_PRESSURE"] == "1"
    var dismissedUntil: Date?
    var dismissedUntilClear = false
    /// Signature des fournisseurs indisponibles écartée ("Dismiss until provider status changes").
    var dismissedProviders: String = UserDefaults.standard.string(forKey: "fondation.shell.dismissedProviders") ?? "" {
        didSet { UserDefaults.standard.set(dismissedProviders, forKey: "fondation.shell.dismissedProviders") }
    }
    /// Version du binaire fondationd sur disque, comparée à celle du serveur ("Restart to update").
    /// `FONDATION_DISK_VERSION` simule un binaire plus récent sur disque (preuve de "Restart to update").
    var diskDaemonVersion: String? = ProcessInfo.processInfo.environment["FONDATION_DISK_VERSION"]
    var checking = false
    var updateLater = false
    /// Échec de la vérification (aucun binaire lisible) : pilule avec Retry / Dismiss.
    /// `FONDATION_UPDATE_FAIL=1` simule l'échec (preuve sans toucher aux binaires installés).
    var checkFailed = false
    var failDismissed = false
    private var source: DispatchSourceMemoryPressure?

    init() {
        let s = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .main)
        s.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let ev = s.data
                self.pressure = ev.contains(.warning) || ev.contains(.critical)
                if !self.pressure { self.dismissedUntilClear = false }
            }
        }
        s.resume()
        source = s
    }

    var showPressure: Bool {
        guard pressure, !dismissedUntilClear else { return false }
        if let d = dismissedUntil, d > Date() { return false }
        return true
    }

    func checkForUpdates() {
        checking = true
        Task.detached {
            // The app's own embedded daemon first: a normal install has no fondationd on PATH.
            let candidates = [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/fondationd").path,
                              "/usr/local/bin/fondationd", "/opt/homebrew/bin/fondationd",
                              NSHomeDirectory() + "/.cargo/bin/fondationd"]
            var v: String?
            for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
                let p = Process(); p.executableURL = URL(fileURLWithPath: c); p.arguments = ["--version"]
                let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
                if (try? p.run()) != nil {
                    p.waitUntilExit()
                    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    // `fondationd 0.1.0 (e8f3ae3b0add)`: the version is the first token starting
                    // with a digit, not the trailing build hash (that never matched the running
                    // server's `daemon_version`, so a false update showed and never finished).
                    v = out.split(whereSeparator: { $0 == " " || $0 == "\n" })
                        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { $0.first?.isNumber == true }
                    break
                }
            }
            let simulatedFail = ProcessInfo.processInfo.environment["FONDATION_UPDATE_FAIL"] == "1"
            try? await Task.sleep(for: .milliseconds(simulatedFail ? 1200 : 400))
            await MainActor.run {
                self.diskDaemonVersion = simulatedFail ? nil : v
                self.checkFailed = simulatedFail || v == nil
                if self.checkFailed { self.failDismissed = false }
                self.checking = false
            }
        }
    }
}

struct SidebarHealthFooter: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Bindable var health: HostHealth = .shared
    let onOpenProviders: () -> Void
    let onRestartDaemon: () -> Void
    @State private var showUpdate = false
    @State private var showEverything = false
    @State private var updater = AppUpdater.shared
    /// Compte à rebours avant le redémarrage, puis attente du retour du serveur.
    private enum RestartPhase: Equatable { case idle, countdown(Int), restarting(Date) }
    @State private var restart: RestartPhase = .idle
    @State private var restartTick = Date()

    private var unavailable: [ProviderInstanceStatus] { store.providers.filter { !$0.available } }
    private var providerSig: String { unavailable.map(\.instanceId).sorted().joined(separator: ",") }
    private var updateReady: Bool {
        guard let disk = health.diskDaemonVersion, let run = store.shell?.environment.daemonVersion else { return false }
        return disk != run
    }

    /// Où ce pied se dessine : la ligne d'alerte au-dessus des icônes (seulement quand il y a
    /// quelque chose à faire), ou le témoin discret au bout de la ligne d'icônes (tout va bien).
    enum Placement { case banner, indicator }
    var placement: Placement = .banner

    /// Ce qui demande une action, du plus urgent au moins urgent.
    enum Issue: Equatable { case connection, memory, providers, checkFailed, update }

    private var issue: Issue? {
        if !store.isConnected || ProcessInfo.processInfo.environment["FONDATION_BANNER"] == "offline" { return .connection }
        if health.showPressure { return .memory }
        if !unavailable.isEmpty && health.dismissedProviders != providerSig { return .providers }
        if health.checkFailed && !health.failDismissed && !health.checking { return .checkFailed }
        if updateReady && !health.updateLater { return .update }
        return nil
    }

    var body: some View {
        switch placement {
        case .banner:
            Group {
                if let issue { banner(issue).padding(.horizontal, 8).padding(.bottom, 4).transition(.opacity) }
            }
            .animation(.easeOut(duration: 0.18), value: issue)
            .sheet(isPresented: $showEverything) { updateEverything }
        case .indicator:
            if issue == nil { indicator }
        }
    }

    @ViewBuilder private func banner(_ issue: Issue) -> some View {
        switch issue {
        case .connection:
            // Après 3 s de coupure : ambre "Reconnecting", rouge "Offline".
            let phase = ConnectionPhase.of(store)
            let offline = phase == .unavailable
            AfterDisconnectDelay(delay: ProcessInfo.processInfo.environment["FONDATION_BANNER"] == "offline" ? 0 : 3) {
                SidebarStatusBanner(tint: offline ? FStyle.removed : FondationPalette.amber, title: offline ? "Offline" : "Reconnecting…", pulse: !offline) {
                    SidebarStatusAction(title: "Retry") { store.reconnect(to: store.baseURL) }
                }
                .help(store.lastError.map { "\($0). Click Retry." } ?? "The server does not answer")
                .accessibilityIdentifier("fd.connection.banner")
            }
        case .memory:
            Menu {
                Text("This machine is low on memory")
                Divider()
                let working = (store.shell?.activeThreads ?? []).filter { $0.runState.isWorking }
                ForEach(working) { t in Button("Force stop \(t.title)") { Task { await store.cancelRun(threadId: t.id) } } }
                if !working.isEmpty { Divider() }
                Menu("Dismiss notice") {
                    Button("Until it clears") { health.dismissedUntilClear = true }
                    Button("For 1 hour") { health.dismissedUntil = Date().addingTimeInterval(3600) }
                    Button("Until tomorrow") { health.dismissedUntil = Calendar.current.startOfDay(for: Date().addingTimeInterval(86400)) }
                }
            } label: {
                SidebarStatusBanner(tint: FondationPalette.amber, title: "Memory is low", pulse: true) {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(FStyle.fg(scheme).opacity(0.5)).frame(width: 20)
                }
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .help("Host pressure warning").accessibilityLabel("Memory is low")
        case .providers:
            SidebarStatusBanner(tint: FondationPalette.amber,
                                title: unavailable.count == 1 ? "\(unavailable[0].label) needs setup" : "\(unavailable.count) providers need setup") {
                SidebarStatusAction(title: "Set up", action: onOpenProviders)
                SidebarStatusClose(help: "Dismiss until provider status changes") { health.dismissedProviders = providerSig }
            }
        case .checkFailed:
            SidebarStatusBanner(tint: FStyle.removed, title: "Update check failed") {
                SidebarStatusAction(title: "Retry") { health.checkForUpdates() }
                SidebarStatusClose(help: "Dismiss") { health.failDismissed = true }
            }
            .help("Could not read the installed fondationd version")
        case .update:
            SidebarStatusBanner(tint: FStyle.working, title: "Update ready") {
                SidebarStatusAction(title: "Restart") { showUpdate = true }
                    .popover(isPresented: $showUpdate, arrowEdge: .top) { updatePopover }
            }
        }
    }

    /// Tout va bien : un point (vert en direct, ambre sinon) ; un clic vérifie les mises à jour.
    private var indicator: some View {
        Button { health.checkForUpdates() } label: {
            Group {
                if health.checking {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                } else {
                    Circle().fill(store.isRealtimeStreaming ? FStyle.done : FondationPalette.amber).frame(width: 6, height: 6)
                }
            }
            .frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(health.checking ? "Checking for updates…" : "Connected. Click to check for updates (\(store.shell?.environment.daemonVersion ?? "?"), \(store.shell?.environment.rssMegabytes ?? ""))")
        .accessibilityLabel(health.checking ? "Checking for updates" : "Check for updates")
    }

    private var updatePopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Update available").font(.system(size: 13, weight: .semibold))
            Text("fondationd \(health.diskDaemonVersion ?? "") is installed; the running server is \(store.shell?.environment.daemonVersion ?? "").")
                .font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme)).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Later") { health.updateLater = true; showUpdate = false }
                Spacer()
                Button("Update…") { showUpdate = false; showEverything = true }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(14).frame(width: 280)
    }

    /// UpdateEverythingDialog : This app, Server, Machine, Providers ; Cancel / Update.
    /// Le serveur redémarre en dernier ("restarts last"), après 5 s ("Restart in 5s", annulable) ;
    /// sans retour au bout de 2 minutes : "Not back after 2 minutes" et "Copy relaunch command".
    private var updateEverything: some View {
        let working = (store.shell?.activeThreads ?? []).filter { $0.runState.isWorking }.count
        return VStack(alignment: .leading, spacing: 10) {
            Text("Update everything").font(.system(size: 15, weight: .semibold))
            HStack {
                Text("This app").font(.system(size: 13))
                Spacer()
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    .font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme))
                if updater.isAvailable {
                    Button("Download and install") { updater.checkForUpdates() }
                        .controlSize(.small).disabled(!updater.canCheckForUpdates)
                        .help("Check for a new Fondation app and install it")
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text("Server").font(.system(size: 13))
                Text("restarts last").font(.system(size: 11)).foregroundStyle(FStyle.fgMuted(scheme))
                Spacer()
                Text("\(store.shell?.environment.daemonVersion ?? "?") → \(health.diskDaemonVersion ?? "?")")
                    .font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme))
            }
            row("Machine", store.shell?.environment.name ?? "")
            ForEach(store.providers) { p in row(p.label, p.version ?? (p.available ? "" : "Not installed")) }
            if working > 0 {
                Text("\(working) can resume after the restart.").font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme))
            }
            restartStatus
            HStack {
                if case .restarting = restart, restartMinutes >= 2 {
                    Button("Copy relaunch command") {
                        _ = shellCopy(DaemonSupervisor.relaunchCommand, what: "the relaunch command")
                    }
                }
                Spacer()
                Button(restart == .idle ? "Cancel" : "Close") {
                    if case .countdown = restart { restart = .idle } else { showEverything = false }
                }
                .keyboardShortcut(.cancelAction)
                if restart == .idle {
                    Button("Update") { restart = .countdown(5) }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(18).frame(width: 380)
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { now in
            restartTick = now
            switch restart {
            case .countdown(let s) where s <= 1:
                restart = .restarting(now)
                Task {
                    if let url = await DaemonSupervisor.current?.restartOwnedDaemon() { store.reconnect(to: url) }
                    onRestartDaemon()
                }
            case .countdown(let s): restart = .countdown(s - 1)
            case .restarting(let since):
                // Retour : connecté, et sur la version installée quand elle est connue.
                let back = store.isConnected && (health.diskDaemonVersion == nil || store.shell?.environment.daemonVersion == health.diskDaemonVersion)
                if back && now.timeIntervalSince(since) > 2 { restart = .idle; showEverything = false }
            case .idle: break
            }
        }
        .onDisappear { if case .countdown = restart { restart = .idle } }
    }

    private var restartMinutes: Int {
        guard case .restarting(let since) = restart else { return 0 }
        return Int(restartTick.timeIntervalSince(since) / 60)
    }

    @ViewBuilder private var restartStatus: some View {
        switch restart {
        case .idle: EmptyView()
        case .countdown(let s):
            Text("Restart in \(s)s").font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(FStyle.fg(scheme))
        case .restarting:
            if restartMinutes >= 2 {
                Text("Not back after \(restartMinutes) minutes").font(.system(size: 12, weight: .medium)).foregroundStyle(FondationPalette.amber)
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Restarting…").font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme))
                }
            }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).font(.system(size: 13)); Spacer(); Text(v).font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme)) }
    }

}

// ── Aperçu au survol d'une ligne (ThreadHoverCard) ──

struct ThreadHoverCard: View {
    @Environment(\.colorScheme) private var scheme
    let thread: ThreadSummary
    let projectName: String
    let base: URL
    @State private var preview: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(thread.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(FStyle.textStrong(scheme)).lineLimit(2)
            HStack(spacing: 6) {
                FProjectBadge(name: projectName, size: 14)
                Text(projectName).font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme))
                if let b = thread.branch { Text("· \(b)").font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme)) }
                Spacer()
                ThreadStatusLabel(thread: thread)
            }
            if !preview.isEmpty {
                Divider()
                ForEach(Array(preview.enumerated()), id: \.offset) { _, l in
                    Text(l).font(.system(size: 12)).foregroundStyle(FStyle.text(scheme)).lineLimit(3)
                }
            }
            HStack(spacing: 10) {
                if thread.diffAdded + thread.diffRemoved > 0 {
                    Text("+\(thread.diffAdded)").foregroundStyle(FStyle.done)
                    Text("-\(thread.diffRemoved)").foregroundStyle(FStyle.removed)
                }
                Spacer()
                Text("Updated \(FStyle.relative(thread.updatedAtMs))").foregroundStyle(FStyle.fgMuted(scheme))
            }
            .font(.system(size: 11, design: .monospaced))
        }
        .padding(12)
        .frame(width: 300, alignment: .leading)
        .fPopoverChrome(radius: 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Thread preview: \(thread.title)")
        .task(id: thread.id) {
            guard let page = await SidebarAPI.page(base, thread.id) else { return }
            let msgs = page.items.filter { $0.kind.type == "user_message" || $0.kind.type == "assistant_message" || $0.kind.type == "agent_message" }
            preview = msgs.suffix(2).compactMap { i in (i.kind.text ?? i.kind.markdown).map { (i.kind.type == "user_message" ? "You: " : "") + $0.replacingOccurrences(of: "\n", with: " ") } }
        }
    }
}

/// Survol d'une ligne de thread : état de survol, puis aperçu (ThreadHoverCard) après un court délai.
struct ThreadHoverPreview: ViewModifier {
    let thread: ThreadSummary
    @Binding var hovered: String?
    @Binding var card: String?
    let suppressed: Bool
    let projectName: String
    let store: FondationStoreViewModel

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                hovered = inside ? thread.id : (hovered == thread.id ? nil : hovered)
                if inside {
                    let id = thread.id
                    // The pointer rests on the row: its messages are fetched now, so a click shows them
                    // at once. A pointer that only crosses the list fetches nothing.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        if hovered == id { Task { await store.prefetchThread(thread) } }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        if hovered == id && !suppressed { card = id }
                    }
                } else if card == thread.id { card = nil }
            }
            .popover(isPresented: Binding(get: { card == thread.id }, set: { if !$0, card == thread.id { card = nil } }), arrowEdge: .trailing) {
                ThreadHoverCard(thread: thread, projectName: projectName, base: store.baseURL)
            }
    }
}

private struct SidebarEmptyLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.icon.font(.system(size: 10, weight: .medium)); configuration.title }
    }
}

/// État vide de la sidebar sans projet : "No projects yet" + "Add project".
struct SidebarEmptyProjects: View {
    @Environment(\.colorScheme) private var scheme
    let onAddProject: () -> Void
    var body: some View {
        VStack(spacing: 8) {
            Text("No projects yet").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
            Button(action: onAddProject) {
                Label("Add project", systemImage: "plus").font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.fg(scheme))
                    .labelStyle(SidebarEmptyLabelStyle())
                    .padding(.horizontal, 10).frame(height: 24)
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(FStyle.border(scheme), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add project")
        }
        .frame(maxWidth: .infinity).padding(.vertical, 18)
    }
}

// ── Sections de la sidebar : "Show N more" / "Show less" (dossiers), Settled paginé ──

@MainActor
@Observable
final class SidebarSectionState {
    /// 6 threads visibles par dossier de projet (Boring sidebar).
    static let folderLimit = 6
    /// L'étagère Settled charge 25 threads de plus à chaque "Show N more".
    static let settledPage = 25
    var expandedProjects: Set<String> = []
    var settledLimit = SidebarSectionState.settledPage
    enum Load { case idle, loading, failed }
    var settledLoad: Load = .idle

    /// Recharge les threads réglés ; `false` si la requête échoue (FONDATION_FAIL_SETTLED=1 pour la tester).
    static func loadSettled(_ store: FondationStoreViewModel) async -> Bool {
        if ProcessInfo.processInfo.environment["FONDATION_FAIL_SETTLED"] == "1" {
            try? await Task.sleep(for: .milliseconds(400))
            return false
        }
        guard let (data, resp) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/shell/archived")),
              (resp as? HTTPURLResponse)?.statusCode ?? 500 < 400,
              let list = try? JSONDecoder().decode([ThreadSummary].self, from: data) else { return false }
        store.settledThreads = list
        return true
    }
}

/// Ligne "Show N more" / "Show less" sous un dossier de projet.
struct ProjectFolderMoreRow: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var state: SidebarSectionState
    let projectId: String
    let hidden: Int
    var body: some View {
        if hidden > 0 {
            let expanded = state.expandedProjects.contains(projectId)
            Button {
                if expanded { state.expandedProjects.remove(projectId) } else { state.expandedProjects.insert(projectId) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).rotationEffect(.degrees(expanded ? 180 : 0))
                    Text(expanded ? "Show less" : "Show \(hidden) more").font(FStyle.small)
                    Spacer()
                }
                .foregroundStyle(FStyle.textMuted(scheme))
                .padding(.leading, 36).frame(height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
        }
    }
}

/// Ligne de l'étagère Settled : "Show N more" (25 au plus), "Loading", "Could not load older threads. Retry".
struct SettledMoreRow: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var state: SidebarSectionState
    let loaded: Int
    let total: Int
    let load: () async -> Bool
    var body: some View {
        let remaining = total - min(loaded, state.settledLimit)
        if remaining > 0 {
            Button {
                guard state.settledLoad != .loading else { return }
                state.settledLoad = .loading
                Task {
                    let ok = await load()
                    state.settledLoad = ok ? .idle : .failed
                    if ok { state.settledLimit += SidebarSectionState.settledPage }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                    Text(label(remaining)).font(FStyle.small)
                    Spacer()
                }
                .foregroundStyle(FStyle.textMuted(scheme))
                .padding(.leading, 18).frame(height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
        }
    }
    private func label(_ remaining: Int) -> String {
        switch state.settledLoad {
        case .loading: return "Loading"
        case .failed: return "Could not load older threads. Retry"
        case .idle: return "Show \(min(remaining, SidebarSectionState.settledPage)) more"
        }
    }
}
