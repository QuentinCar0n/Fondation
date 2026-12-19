import AppKit
import FondationKit
import SwiftUI

// First-run guide on the Mac (launch work: install to a first working chat). A checklist at the
// top of WelcomeView: Fondation service, Claude Code or Codex, a project folder, the iPhone
// (optional), the first chat. Each state is read live from the store (FondationKit
// SetupProgress), so quitting half way resumes at the same step; the agent rows, project
// discovery and phone QR of WelcomeView below stay the detailed tools. "Skip setup" ends the
// guide for good; Help > Welcome opens it again.

struct WelcomeSetupChecklist: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @Bindable var store: FondationStoreViewModel
    /// Core agents of the catalog (Claude Code, Codex), for install commands and docs links.
    let agents: [AgentEntry]
    let isReady: (AgentEntry) -> Bool
    /// Reloads the agent catalog and provider statuses (WelcomeView owns the catalog).
    let onRecheck: () async -> Void
    /// Ends the guide: finished or skipped.
    let onFinish: () -> Void

    @State private var pairedDevices = 0
    @State private var skipped = SetupGuideFlags.skipped()
    @State private var rechecking = false
    @State private var restarting = false
    @State private var addingFolder = false
    @State private var showQR = false
    @State private var copiedAgent: String?
    @State private var confirmSkip = false

    private var facts: SetupFacts {
        SetupFacts(serviceRunning: store.isConnected,
                   agentsReady: agents.filter(isReady).count,
                   projectCount: store.shell?.projects.count ?? 0,
                   pairedDevices: pairedDevices,
                   threadCount: (store.shell?.activeThreads.count ?? 0) + Int(store.shell?.settledCount ?? 0))
    }
    private var progress: SetupProgress { SetupProgress(facts: facts, skipped: skipped) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Setup").font(.system(size: 14, weight: OnbColor.semibold)).foregroundStyle(OnbColor.strong(scheme))
                Text("\(progress.doneCount) of \(SetupStep.allCases.count) done").font(.system(size: 12))
                    .foregroundStyle(OnbColor.muted(scheme)).monospacedDigit()
                Spacer()
                OnbButton("Re-check", kind: .ghost, size: .sm, busy: rechecking) { Task { await recheck() } }
                    .disabled(rechecking)
                    .help("Look again for the service, agents, projects and paired devices")
                    .accessibilityIdentifier("fd.onboarding.recheck")
                OnbButton("Skip setup", kind: .ghost, size: .sm) { confirmSkip = true }
                    .help("Close the guide. Help > Welcome opens it again.")
                    .accessibilityIdentifier("fd.onboarding.skip")
            }
            .padding(.bottom, 10)
            ForEach(SetupStep.allCases) { step in
                row(step)
                if step != SetupStep.allCases.last { OnbSeparator().padding(.leading, 32) }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(OnbColor.buttonBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(OnbColor.buttonBorder(scheme), lineWidth: 1))
        .padding(.bottom, 32)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Setup checklist")
        .accessibilityIdentifier("fd.onboarding.checklist")
        .task {
            SetupGuideFlags.markShown()
            await refreshPaired()
        }
        // While the code is on screen, notice the phone as soon as it pairs.
        .task(id: showQR) {
            guard showQR else { return }
            while !Task.isCancelled && pairedDevices == 0 {
                try? await Task.sleep(for: .seconds(3))
                await refreshPaired()
            }
            if pairedDevices > 0 { showQR = false }
        }
        .confirmationDialog("Skip setup?", isPresented: $confirmSkip) {
            Button("Skip setup") { finish(openChat: false) }
                .accessibilityIdentifier("fd.onboarding.skipConfirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can open this guide again from Help > Welcome.")
        }
    }

    // MARK: Rows

    @ViewBuilder private func row(_ step: SetupStep) -> some View {
        let state = progress.state(step)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 0) {
                mark(state).frame(width: 32, alignment: .leading)
                VStack(alignment: .leading, spacing: 1) {
                    Text(step.title).font(.system(size: 13, weight: OnbColor.medium))
                        .foregroundStyle(state == .waiting ? OnbColor.muted(scheme) : OnbColor.strong(scheme))
                    Text(detail(step, state)).font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                if state == .current || (state == .skipped && step == .phone) { actions(step) }
            }
            .frame(minHeight: 40)
            if state == .current { expanded(step).padding(.leading, 32) }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(step.title), \(label(state))")
        // E2E contract: one row per step; its label ends with the state (", done", ", to do now"...).
        .accessibilityIdentifier("fd.onboarding.step.\(step.rawValue)")
    }

    private func mark(_ state: SetupStepState) -> some View {
        Group {
            switch state {
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(OnbColor.ready)
            case .current: Image(systemName: "circle.dotted").foregroundStyle(OnbColor.accent(scheme))
            case .skipped: Image(systemName: "minus.circle").foregroundStyle(OnbColor.muted(scheme))
            case .waiting: Image(systemName: "circle").foregroundStyle(OnbColor.muted(scheme).opacity(0.6))
            }
        }
        .font(.system(size: 14))
        .accessibilityHidden(true)
    }

    private func label(_ state: SetupStepState) -> String {
        switch state {
        case .done: "done"
        case .current: "to do now"
        case .skipped: "skipped"
        case .waiting: "later"
        }
    }

    private func detail(_ step: SetupStep, _ state: SetupStepState) -> String {
        switch (step, state) {
        case (.service, .done): return "Running on this Mac."
        case (.service, _): return "Not running. Fondation needs it to run agents."
        case (.agent, .done):
            let names = agents.filter(isReady).map(\.label)
            return names.isEmpty ? "Ready." : names.joined(separator: ", ") + " ready."
        case (.project, .done):
            let n = facts.projectCount
            return "\(n) project\(n == 1 ? "" : "s") added."
        case (.phone, .done):
            return pairedDevices == 1 ? "1 device paired." : "\(pairedDevices) devices paired."
        case (.phone, .skipped): return "Skipped. You can pair later from Settings > About > Mobile app."
        case (.firstChat, .done): return "You're ready."
        default: return step.hint
        }
    }

    @ViewBuilder private func actions(_ step: SetupStep) -> some View {
        HStack(spacing: 6) {
            switch step {
            case .service:
                OnbButton("Restart", kind: .primary, size: .sm, busy: restarting) { Task { await restartService() } }
                    .disabled(restarting)
            case .agent:
                OnbButton("Check again", kind: .outline, size: .sm, busy: rechecking) { Task { await recheck() } }
                    .disabled(rechecking)
            case .project:
                OnbButton("Choose folder…", kind: .primary, size: .sm, busy: addingFolder) { chooseFolder() }
                    .disabled(addingFolder || !store.isConnected)
            case .phone:
                if skipped.contains(.phone) {
                    OnbButton("Pair now", kind: .ghost, size: .sm) { setSkipped(.phone, false); openQR() }
                } else {
                    OnbButton(showQR ? "Hide code" : "Show code", kind: .outline, size: .sm) {
                        if showQR { showQR = false } else { openQR() }
                    }
                    OnbButton("Skip", kind: .ghost, size: .sm) { showQR = false; setSkipped(.phone, true) }
                        .accessibilityIdentifier("fd.onboarding.phoneSkip")
                }
            case .firstChat:
                OnbButton("Start a chat", kind: .primary, size: .sm) { finish(openChat: true) }
                    .disabled(!progress.isReadyToChat)
                    .help(progress.isReadyToChat ? "Open a new chat in your project" : "Finish the steps above first")
            }
        }
    }

    /// Detail under the current step: what to do when something is missing.
    @ViewBuilder private func expanded(_ step: SetupStep) -> some View {
        switch step {
        case .service:
            FInlineError("Fondation service is not running",
                         detail: "If Restart does not help, use Help > Report a Problem. The report includes the service log, with secrets removed.",
                         retry: { Task { await restartService() } })
        case .agent:
            VStack(alignment: .leading, spacing: 6) {
                if agents.isEmpty && store.isConnected {
                    Text("Loading the list of agents…").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                }
                ForEach(agents.filter { !isReady($0) }) { a in agentHelp(a) }
                Text("Installed in Terminal? Choose Check again. Signing in opens your browser.")
                    .font(.system(size: 11)).foregroundStyle(OnbColor.footer(scheme))
            }
        case .phone:
            if showQR { qr }
        default:
            EmptyView()
        }
    }

    private func agentHelp(_ a: AgentEntry) -> some View {
        HStack(spacing: 8) {
            Text(a.label).font(.system(size: 12, weight: .medium)).foregroundStyle(OnbColor.strong(scheme))
                .frame(width: 96, alignment: .leading)
            if a.installed {
                Text("Installed, not signed in. Use Sign in below.").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
            } else if let cmd = a.installCommandLine {
                Text(cmd).font(.system(size: 11, design: .monospaced)).foregroundStyle(OnbColor.muted(scheme))
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                OnbButton(copiedAgent == a.id ? "Copied" : "Copy", kind: .ghost, size: .sm) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cmd, forType: .string)
                    copiedAgent = a.id
                }
                .accessibilityLabel("Copy install command for \(a.label)")
            } else {
                Text("Not installed.").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
            }
            Spacer(minLength: 4)
            if let d = a.docsUrl, let u = URL(string: d) {
                OnbButton("Docs", kind: .ghost, size: .sm) { openURL(u) }
                    .accessibilityLabel("Open \(a.label) documentation")
            }
        }
    }

    private var qr: some View {
        HStack(alignment: .top, spacing: 16) {
            Group {
                if let p = store.pairingInfo {
                    QRCodeView(payload: p.uri).frame(width: 128, height: 128)
                        .padding(6).background(RoundedRectangle(cornerRadius: 8).fill(Color.white))
                        .accessibilityLabel("Pairing QR code")
                } else {
                    ProgressView().controlSize(.small).frame(width: 140, height: 140)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("1. Install Fondation on your iPhone or iPad.").font(.system(size: 12)).foregroundStyle(OnbColor.strong(scheme))
                Text("2. Open it, tap Pair this iPhone, then scan this code.").font(.system(size: 12)).foregroundStyle(OnbColor.strong(scheme))
                Text("3. If asked, check that both screens show the same code.").font(.system(size: 12)).foregroundStyle(OnbColor.strong(scheme))
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Waiting for your phone…").font(.system(size: 11)).foregroundStyle(OnbColor.muted(scheme))
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: Actions

    private func recheck() async {
        rechecking = true
        defer { rechecking = false }
        if !store.isConnected { await restartService() }
        await onRecheck()
        await refreshPaired()
    }

    private func restartService() async {
        restarting = true
        defer { restarting = false }
        if let url = await DaemonSupervisor.current?.ensureDaemonRunning() { store.reconnect(to: url) }
    }

    private func refreshPaired() async {
        guard store.isConnected else { return }
        if let clients = await store.fetchPairedClients() { pairedDevices = clients.count }
    }

    private func openQR() {
        showQR = true
        if store.pairingInfo == nil { Task { await store.refreshAdminData() } }
    }

    private func setSkipped(_ step: SetupStep, _ on: Bool) {
        if on { skipped.insert(step) } else { skipped.remove(step) }
        SetupGuideFlags.setSkipped(skipped)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add project"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        addingFolder = true
        Task {
            await store.createProject(name: url.lastPathComponent, rootPath: url.path)
            addingFolder = false
        }
    }

    private func finish(openChat: Bool) {
        SetupGuideFlags.markFinished()
        onFinish()
        if openChat {
            // After the overlay closes, so the new chat gets the focus.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                NotificationCenter.default.post(name: .fondationCommand, object: "chat.new")
            }
        }
    }
}
