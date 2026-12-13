import AppKit
import FondationKit
import SwiftUI

// ── Bannières de thread (ThreadActivityBanners, ThreadErrorBanner, useSystemComposerBanners) ──

/// Bannière T3 au-dessus du composer : icône, texte, actions à droite.
struct ShellBanner: View {
    @Environment(\.colorScheme) private var scheme
    enum Tone { case neutral, warning, error }
    let tone: Tone
    let icon: String
    let title: String
    var detail: String? = nil
    var actions: [(String, () -> Void)] = []
    var onDismiss: (() -> Void)? = nil
    var dismissLabel = "Dismiss"
    /// Texte discret avant les actions (T3 : temps écoulé depuis la demande d'arrêt).
    var trailingText: String? = nil
    /// Infobulle du titre (T3 : "This thread last ran on X. Sending will continue on Y.").
    var help: String? = nil

    private var tint: Color {
        switch tone {
        case .neutral: return T3.working
        case .warning: return FondationPalette.amber
        case .error: return T3.removed
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: icon).font(.system(size: 12)).foregroundStyle(tint).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
                    .help(help ?? "")
                if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme)).lineLimit(2) }
            }
            Spacer(minLength: 8)
            if let trailingText {
                Text(trailingText).font(.system(size: 12)).monospacedDigit().foregroundStyle(T3.fgMuted(scheme))
            }
            ForEach(Array(actions.enumerated()), id: \.offset) { _, a in
                Button(action: a.1) {
                    Text(a.0).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fg(scheme))
                        .padding(.horizontal, 9).frame(height: 24)
                        .background(T3.pill(scheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(a.0)
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(T3.fgMuted(scheme))
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(dismissLabel).accessibilityLabel(dismissLabel)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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

/// Toutes les bannières d'un thread ouvert, dans l'ordre T3 (système, activité, erreur).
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
        VStack(spacing: 6) {
            systemBanners
            if let t {
                lifecycleBanner(t)
                MacMissingWorkspaceCard(store: store, thread: t) // ThreadGoalMergeWorkspace.swift
                activityBanners(t)
                MacThreadGoalBanner(store: store, thread: t) // ThreadGoalMergeWorkspace.swift
                usageLimitBanner(t)
                errorBanner(t)
            }
        }
        // T3 : avec des changements non commités, "Switch to <branche>?" avant de restaurer.
        .confirmationDialog("Switch to \(confirmBranch?.branch ?? "")?", isPresented: Binding(get: { confirmBranch != nil }, set: { if !$0 { confirmBranch = nil } }), titleVisibility: .visible) {
            Button("Switch branch") { if let c = confirmBranch { restoreBranch(c.threadId, c.branch) }; confirmBranch = nil }
            Button("Cancel", role: .cancel) { confirmBranch = nil }
        } message: { Text("You have uncommitted changes. They'll carry over to the other branch, or block the switch if they conflict.") }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { state.tick = $0 }
    }

    @ViewBuilder private var systemBanners: some View {
        let env = store.shell?.environment
        if !store.isConnected || ProcessInfo.processInfo.environment["FONDATION_BANNER"] == "offline" {
            ShellBanner(tone: .warning, icon: "wifi.exclamationmark",
                        title: store.shell == nil ? "Connecting to \(env?.name ?? "this Mac")…" : "\(env?.name ?? "This Mac") is offline. Reconnecting…",
                        detail: store.lastError,
                        actions: [("Retry now", { store.startSync() }),
                                  ("Reconnect", { store.reconnect(to: store.baseURL) })])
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

    /// Bannière de cycle de vie T3 : "Snoozed, X left" + Wake now, "Settled <time>" + Un-settle, "Woke from snooze" + Dismiss.
    @ViewBuilder private func lifecycleBanner(_ t: ThreadSummary) -> some View {
        let now = Int64(state.tick.timeIntervalSince1970 * 1000)
        if let until = t.snoozedUntilMs, until > now {
            let far = until >= Int64(SidebarAPI.indefinitely.timeIntervalSince1970 * 1000)
            ShellBanner(tone: .neutral, icon: "clock",
                        title: far ? "Snoozed" : "Snoozed, \(Self.remaining(until - now)) left",
                        actions: [("Wake now", { Task { await SidebarAPI.snooze(store.baseURL, t.id, until: nil); await store.refreshShell() } })])
        } else if let at = t.settledAtMs {
            ShellBanner(tone: .neutral, icon: "checkmark.circle", title: "Settled \(T3.relative(at))",
                        actions: [("Un-settle", { Task { await store.settleThread(t.id, settled: false); await store.refreshShell() } })])
        } else if let until = t.snoozedUntilMs, until <= now {
            ShellBanner(tone: .neutral, icon: "alarm", title: "Woke from snooze",
                        actions: [("Dismiss", { Task { await SidebarAPI.snooze(store.baseURL, t.id, until: nil); await store.refreshShell() } })])
        }
    }

    /// Temps restant compact T3 : "3d", "2h 5m", "12m", "<1m".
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
        // T3 : "Stopping" (temps écoulé) puis, sans réponse 8 s après la demande, "Agent not responding to Stop" + Force stop.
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
        // T3 : "Branch changed from <branche du thread>", infobulle "This thread last ran on X. Sending will continue on Y.",
        // action "Restore branch" / "Restoring..." (bascule directe), croix "Dismiss branch change notice".
        if let start = state.threadBranch[t.id], let now = store.gitStatus?.branch, start != now, !state.dismissed.contains("branch:\(t.id):\(now)") {
            let restoring = state.restoringBranch.contains(t.id)
            ShellBanner(tone: .neutral, icon: "arrow.triangle.branch", title: "Branch changed from \(start)",
                        actions: [(restoring ? "Restoring..." : "Restore branch", {
                            guard !restoring else { return }
                            if (store.gitStatus?.dirtyFiles ?? 0) > 0 { confirmBranch = (t.id, start) } else { restoreBranch(t.id, start) }
                        })],
                        onDismiss: { state.dismissed.insert("branch:\(t.id):\(now)") },
                        dismissLabel: "Dismiss branch change notice",
                        help: "This thread last ran on \(start). Sending will continue on \(now).")
        }
        // T3 (ThreadRouteView `ex`) : pas de bannière pour l'approbation ou la question du thread lui-même
        // (rangée de la timeline et tiroir du composer) ; seulement pour les fils enfants, ci-dessous.
        // T3 : "Subagent waiting" (ou "Side chat waiting" si tous sont des side chats), titres listés,
        // action "Open approval" / "Open question" sur le premier.
        let waiting = children.filter { $0.pendingApprovals > 0 || $0.runState.isAwaitingInput }
        if !t.runState.isAwaitingInput, let child = waiting.first {
            ShellBanner(tone: .neutral, icon: child.pendingApprovals > 0 ? "shield.lefthalf.filled" : "questionmark.bubble",
                        title: waiting.allSatisfy { $0.isSideChat == true } ? "Side chat waiting" : "Subagent waiting",
                        detail: waiting.map(\.title).joined(separator: ", "),
                        actions: [(child.pendingApprovals > 0 ? "Open approval" : "Open question", { onOpenThread(child) })])
        }
    }

    /// Bannière T3 "Usage limit reached" : Resume at reset / Cancel auto-resume / Resume now,
    /// puis Snooze until reset / Wake now. Description : "Resets …", "Resumes …" ou "Reset …".
    @ViewBuilder private func usageLimitBanner(_ t: ThreadSummary) -> some View {
        if t.runState.isPausedLimit {
            let now = Int64(state.tick.timeIntervalSince1970 * 1000)
            ShellBanner(tone: .warning, icon: "gauge.with.dots.needle.100percent", title: "Usage limit reached",
                        detail: usageLimitDetail(t, now: now), actions: usageLimitActions(t, now: now))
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

    private func setAutoResume(_ id: String, _ on: Bool) {
        Task { @MainActor in
            let ok = await store.setAutoResume(threadId: id, on)
            if !ok { ToastCenter.shared.show(.error, "Could not change auto-resume") }
        }
    }

    /// "at 3:45 PM" aujourd'hui, sinon "Dec 13 at 3:45 PM".
    static func resetTime(_ d: Date) -> String {
        let time = d.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(d) { return "at \(time)" }
        return "\(d.formatted(.dateTime.month(.abbreviated).day())) at \(time)"
    }

    @ViewBuilder private func errorBanner(_ t: ThreadSummary) -> some View {
        let key = "error:\(t.id):\(t.runState.runId ?? "")"
        if t.runState.kind == "failed", !state.dismissed.contains(key) {
            let msg = t.runState.message ?? "The run failed."
            ShellBanner(tone: .error, icon: "exclamationmark.triangle", title: "Something went wrong", detail: msg,
                        actions: [("Copy request for admin", {
                            let req = "Please check Fondation on \(store.shell?.environment.name ?? "this Mac"): thread \(t.id) failed with \"\(msg)\"."
                            if shellCopy(req, what: "the request") {
                                ToastCenter.shared.show(.success, "Request copied", description: "Send it to your workspace admin.")
                            }
                        })],
                        onDismiss: { state.dismissed.insert(key) }, dismissLabel: "Dismiss error")
        }
    }
}

/// "Thread unavailable" (T3 ThreadRouteView) : le thread n'existe pas ou son environnement est absent.
struct ThreadUnavailableView: View {
    @Environment(\.colorScheme) private var scheme
    let onOpenEnvironments: () -> Void
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "bubble.left.and.exclamationmark.bubble.right").font(.system(size: 26)).foregroundStyle(T3.fgMuted(scheme))
            Text("Thread unavailable").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
            Text("This thread isn't on a connected environment. Check your connections.")
                .font(.system(size: 13)).foregroundStyle(T3.fgMuted(scheme)).multilineTextAlignment(.center)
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
                .background(T3.hex(0x161617), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(focused ? T3.hex(0x4752A9) : T3.hex(0x303030)))
                .focused($focused)
                .accessibilityLabel("Search projects")
            VStack(spacing: 0) {
                if list.isEmpty {
                    Text(query.isEmpty ? "No other projects." : "No matching projects.").font(.system(size: 13)).foregroundStyle(T3.fgMuted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                ForEach(list) { p in
                    Button { selected = p.id } label: {
                        HStack(spacing: 8) {
                            T3ProjectBadge(name: p.name, size: 16)
                            Text(p.name).font(.system(size: 14)).foregroundStyle(T3.fg(scheme))
                            Text(p.rootPath).font(.system(size: 11)).foregroundStyle(T3.fgMuted(scheme)).lineLimit(1).truncationMode(.head)
                            Spacer()
                            if selected == p.id { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(T3.fg(scheme)) }
                        }
                        .padding(.horizontal, 8).frame(height: 32)
                        .background(selected == p.id ? T3.fg(scheme).opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(p.name)
                }
            }
            .frame(maxHeight: 220)
            HStack(spacing: 6) {
                Button("Choose folder", action: onChooseFolder).buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fg(scheme))
                Button("Continue without project", action: onContinueWithout).buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                Button("Check again", action: onCheckAgain).buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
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
                HStack(spacing: 6) {
                    Text("No other machine is linked.").font(.system(size: 13)).foregroundStyle(T3.fgMuted(scheme))
                    Button("Link one in Settings", action: onLinkMachine).buttonStyle(.plain)
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(T3.fg(scheme))
                }
            } else {
                Picker("Machine", selection: $selected) {
                    Text("Choose a machine").tag(String?.none)
                    ForEach(machines) { m in Text("\(m.name) (\(m.status))").tag(Optional(m.environmentId)) }
                }
                .labelsHidden()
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
    /// Échec de la vérification (aucun binaire lisible) : pilule T3 avec Retry / Dismiss.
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
            let candidates = ["/usr/local/bin/fondationd", "/opt/homebrew/bin/fondationd",
                              NSHomeDirectory() + "/.cargo/bin/fondationd"]
            var v: String?
            for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
                let p = Process(); p.executableURL = URL(fileURLWithPath: c); p.arguments = ["--version"]
                let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
                if (try? p.run()) != nil {
                    p.waitUntilExit()
                    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    v = out.split(separator: " ").last.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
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

    private var unavailable: [ProviderInstanceStatus] { store.providers.filter { !$0.available } }
    private var providerSig: String { unavailable.map(\.instanceId).sorted().joined(separator: ",") }
    private var updateReady: Bool {
        guard let disk = health.diskDaemonVersion, let run = store.shell?.environment.daemonVersion else { return false }
        return disk != run
    }

    var body: some View {
        HStack(spacing: 4) {
            if !store.isConnected {
                pill(icon: "wifi.slash", text: store.shell == nil ? "Connecting…" : "Offline", tint: T3.removed, help: "Retry") { store.startSync() }
            } else if health.showPressure {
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
                    HStack(spacing: 4) { Image(systemName: "memorychip"); Text("Low memory") }
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(FondationPalette.amber)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("Host pressure warning").accessibilityLabel("Host pressure warning")
            } else if !unavailable.isEmpty && health.dismissedProviders != providerSig {
                HStack(spacing: 2) {
                    pill(icon: "exclamationmark.circle", text: unavailable.count == 1 ? "\(unavailable[0].label) needs setup" : "\(unavailable.count) providers need setup",
                         tint: FondationPalette.amber, help: "Open Providers settings", action: onOpenProviders)
                    Button { health.dismissedProviders = providerSig } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(T3.fgMuted(scheme)).frame(width: 16, height: 16)
                    }
                    .buttonStyle(.plain).help("Dismiss until provider status changes").accessibilityLabel("Dismiss until provider status changes")
                }
            } else if health.checking {
                pill(icon: "arrow.triangle.2.circlepath", text: "Checking for updates…", tint: T3.fgMuted(scheme), help: "Checking…") {}
            } else if health.checkFailed && !health.failDismissed {
                HStack(spacing: 2) {
                    pill(icon: "exclamationmark.triangle", text: "Update check failed", tint: T3.removed, help: "Could not read the installed fondationd version") { health.checkForUpdates() }
                    Button("Retry") { health.checkForUpdates() }.buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(T3.fg(scheme)).padding(.horizontal, 4)
                    Button("Dismiss") { health.failDismissed = true }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(T3.fgMuted(scheme)).padding(.horizontal, 4)
                }
            } else if updateReady && !health.updateLater {
                pill(icon: "arrow.down.circle", text: "Restart to update", tint: T3.working, help: "Update available") { showUpdate = true }
                    .popover(isPresented: $showUpdate, arrowEdge: .top) { updatePopover }
            } else {
                Button { health.checkForUpdates() } label: {
                    Circle().fill(store.isRealtimeStreaming ? T3.done : FondationPalette.amber).frame(width: 6, height: 6)
                        .frame(width: 16, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(health.checking ? "Checking…" : "Check for updates (\(store.shell?.environment.daemonVersion ?? "?"), \(store.shell?.environment.rssMegabytes ?? ""))")
                .accessibilityLabel(health.checking ? "Checking…" : "Check for updates")
            }
        }
        .sheet(isPresented: $showEverything) { updateEverything }
    }

    private var updatePopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Update available").font(.system(size: 13, weight: .semibold))
            Text("fondationd \(health.diskDaemonVersion ?? "") is installed; the running server is \(store.shell?.environment.daemonVersion ?? "").")
                .font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme)).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Later") { health.updateLater = true; showUpdate = false }
                Spacer()
                Button("Update…") { showUpdate = false; showEverything = true }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(14).frame(width: 280)
    }

    /// UpdateEverythingDialog : This app, Server, Machine, Providers ; Cancel / Update.
    private var updateEverything: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Update everything").font(.system(size: 15, weight: .semibold))
            row("This app", Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            row("Server", "\(store.shell?.environment.daemonVersion ?? "?") → \(health.diskDaemonVersion ?? "?")")
            row("Machine", store.shell?.environment.name ?? "")
            ForEach(store.providers) { p in row(p.label, p.version ?? (p.available ? "" : "Not installed")) }
            HStack {
                Spacer()
                Button("Cancel") { showEverything = false }.keyboardShortcut(.cancelAction)
                Button("Update") { showEverything = false; onRestartDaemon() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 360)
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).font(.system(size: 13)); Spacer(); Text(v).font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme)) }
    }

    private func pill(icon: String, text: String, tint: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) { Image(systemName: icon).font(.system(size: 10)); Text(text).font(.system(size: 11, weight: .medium)).lineLimit(1) }
                .foregroundStyle(tint).padding(.horizontal, 7).frame(height: 22)
                .background(tint.opacity(0.1), in: Capsule())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(text)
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
            Text(thread.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(T3.textStrong(scheme)).lineLimit(2)
            HStack(spacing: 6) {
                T3ProjectBadge(name: projectName, size: 14)
                Text(projectName).font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                if let b = thread.branch { Text("· \(b)").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme)) }
                Spacer()
                ThreadStatusLabel(thread: thread)
            }
            if !preview.isEmpty {
                Divider()
                ForEach(Array(preview.enumerated()), id: \.offset) { _, l in
                    Text(l).font(.system(size: 12)).foregroundStyle(T3.text(scheme)).lineLimit(3)
                }
            }
            HStack(spacing: 10) {
                if thread.diffAdded + thread.diffRemoved > 0 {
                    Text("+\(thread.diffAdded)").foregroundStyle(T3.done)
                    Text("-\(thread.diffRemoved)").foregroundStyle(T3.removed)
                }
                Spacer()
                Text("Updated \(T3.relative(thread.updatedAtMs))").foregroundStyle(T3.fgMuted(scheme))
            }
            .font(.system(size: 11, design: .monospaced))
        }
        .padding(12)
        .frame(width: 300, alignment: .leading)
        .t3PopoverChrome(radius: 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Thread preview: \(thread.title)")
        .task(id: thread.id) {
            guard let page = await SidebarAPI.page(base, thread.id) else { return }
            let msgs = page.items.filter { $0.kind.type == "user_message" || $0.kind.type == "assistant_message" || $0.kind.type == "agent_message" }
            preview = msgs.suffix(2).compactMap { i in (i.kind.text ?? i.kind.markdown).map { (i.kind.type == "user_message" ? "You: " : "") + $0.replacingOccurrences(of: "\n", with: " ") } }
        }
    }
}

/// Survol d'une ligne de thread : état de survol, puis aperçu T3 (ThreadHoverCard) après un court délai.
struct ThreadHoverPreview: ViewModifier {
    let thread: ThreadSummary
    @Binding var hovered: String?
    @Binding var card: String?
    let suppressed: Bool
    let projectName: String
    let base: URL

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                hovered = inside ? thread.id : (hovered == thread.id ? nil : hovered)
                if inside {
                    let id = thread.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        if hovered == id && !suppressed { card = id }
                    }
                } else if card == thread.id { card = nil }
            }
            .popover(isPresented: Binding(get: { card == thread.id }, set: { if !$0, card == thread.id { card = nil } }), arrowEdge: .trailing) {
                ThreadHoverCard(thread: thread, projectName: projectName, base: base)
            }
    }
}

private struct SidebarEmptyLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.icon.font(.system(size: 10, weight: .medium)); configuration.title }
    }
}

/// État vide T3 de la sidebar sans projet : "No projects yet" + "Add project".
struct SidebarEmptyProjects: View {
    @Environment(\.colorScheme) private var scheme
    let onAddProject: () -> Void
    var body: some View {
        VStack(spacing: 8) {
            Text("No projects yet").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
            Button(action: onAddProject) {
                Label("Add project", systemImage: "plus").font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fg(scheme))
                    .labelStyle(SidebarEmptyLabelStyle())
                    .padding(.horizontal, 10).frame(height: 24)
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(T3.border(scheme), lineWidth: 1))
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
    /// T3 : 6 threads visibles par dossier de projet (Boring sidebar).
    static let folderLimit = 6
    /// T3 : l'étagère Settled charge 25 threads de plus à chaque "Show N more".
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
        guard let (data, resp) = try? await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/shell/archived")),
              (resp as? HTTPURLResponse)?.statusCode ?? 500 < 400,
              let list = try? JSONDecoder().decode([ThreadSummary].self, from: data) else { return false }
        store.settledThreads = list
        return true
    }
}

/// Ligne T3 "Show N more" / "Show less" sous un dossier de projet.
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
                    Text(expanded ? "Show less" : "Show \(hidden) more").font(T3.small)
                    Spacer()
                }
                .foregroundStyle(T3.textMuted(scheme))
                .padding(.leading, 36).frame(height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
        }
    }
}

/// Ligne T3 de l'étagère Settled : "Show N more" (25 au plus), "Loading", "Could not load older threads. Retry".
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
                    Text(label(remaining)).font(T3.small)
                    Spacer()
                }
                .foregroundStyle(T3.textMuted(scheme))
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
