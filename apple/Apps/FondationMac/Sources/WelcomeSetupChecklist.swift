import AppKit
import FondationKit
import SwiftUI

// First-run guide on the Mac, install to a first working chat: the only list of WelcomeView.
// Required steps first (Fondation service, Claude Code or Codex, a project folder, the first
// chat), then the two optional ones (account, iPhone), which never hold up the first chat. Each
// state is read live from the store (FondationKit SetupProgress), so quitting half way resumes at
// the same step. A row is one line; what a step needs opens under it when it is the current one
// or when its button is pressed. "Skip setup" ends the guide for good; Help > Welcome opens it again.

struct WelcomeSetupChecklist<AgentRows: View, FoundProjects: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    /// Core agents of the catalog (Claude Code, Codex).
    let agents: [AgentEntry]
    let isReady: (AgentEntry) -> Bool
    let findingProjects: Bool
    /// Reloads the agent catalog and provider statuses (WelcomeView owns the catalog).
    let onRecheck: () async -> Void
    let onFindProjects: () -> Void
    /// Ends the guide: finished or skipped.
    let onFinish: () -> Void
    /// Set up and sign in rows of the agents, and the projects found on this Mac.
    @ViewBuilder let agentRows: () -> AgentRows
    @ViewBuilder let foundProjects: () -> FoundProjects

    @State private var account: AccountStore?
    @State private var pairedDevices = 0
    /// Rows opened by their button; the current step is open on its own.
    @State private var opened: Set<SetupStep> = ProcessInfo.processInfo.environment["FONDATION_WELCOME_PHONE"] == "1" ? [.phone] : []
    @State private var rechecking = false
    @State private var restarting = false
    @State private var addingFolder = false
    @State private var confirmSkip = false

    private var progress: SetupProgress {
        SetupProgress(facts: SetupFacts(
            serviceRunning: store.isConnected,
            agentsReady: agents.filter(isReady).count,
            projectCount: store.shell?.projects.count ?? 0,
            pairedDevices: pairedDevices,
            threadCount: (store.shell?.activeThreads.count ?? 0) + Int(store.shell?.settledCount ?? 0),
            signedIn: account?.isSignedIn ?? false))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Welcome to Fondation").textFont(.style(.title, weight: .medium)).foregroundStyle(OnbColor.strong(scheme))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                if progress.current == nil {
                    OnbButton("Close", kind: .ghost, size: .sm) { finish(openChat: false) }
                        .accessibilityIdentifier("fd.onboarding.close")
                } else {
                    OnbButton("Skip setup", kind: .ghost, size: .sm) { confirmSkip = true }
                        .help("Close the guide. Help > Welcome opens it again.")
                        .accessibilityIdentifier("fd.onboarding.skip")
                }
            }
            .padding(.bottom, 24)
            card(SetupStep.required)
            Text("Optional").textFont(.style(.callout)).foregroundStyle(OnbColor.muted(scheme))
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 24).padding(.bottom, 8).padding(.leading, 16)
            card(SetupStep.optional)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Setup checklist")
        .accessibilityIdentifier("fd.onboarding.checklist")
        .task {
            SetupGuideFlags.markShown()
            account = await AccountStore.loadShared()
        }
        .task(id: store.isConnected) { await refreshPaired() }
        // While the code is on screen, notice the phone as soon as it pairs.
        .task(id: opened.contains(.phone)) {
            guard opened.contains(.phone) else { return }
            if store.pairingInfo == nil { await store.refreshAdminData() }
            while !Task.isCancelled && pairedDevices == 0 {
                try? await Task.sleep(for: .seconds(3))
                await refreshPaired()
            }
        }
        .onChange(of: pairedDevices) { old, new in
            if old == 0 && new > 0 { opened.remove(.phone) }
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

    private func card(_ steps: [SetupStep]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(steps) { step in
                row(step)
                if step != steps.last { OnbSeparator().padding(.leading, 28) }
            }
        }
        .padding(.horizontal, 16)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(OnbColor.buttonBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(OnbColor.buttonBorder(scheme), lineWidth: 1))
    }

    private func row(_ step: SetupStep) -> some View {
        let state = progress.state(step)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                mark(state).frame(width: 20, alignment: .leading)
                Text(step.title).textFont(.style(.body))
                    .foregroundStyle(state == .waiting ? OnbColor.muted(scheme) : OnbColor.strong(scheme))
                Spacer(minLength: 12)
                if state == .done, let value = value(step) {
                    Text(value).textFont(.style(.callout)).foregroundStyle(OnbColor.muted(scheme)).lineLimit(1).monospacedDigit()
                }
                actions(step, state)
            }
            .frame(minHeight: 48)
            if state == .current || opened.contains(step) {
                detail(step).padding(.leading, 28)
            }
        }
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
            case .waiting, .optional: Image(systemName: "circle").foregroundStyle(OnbColor.muted(scheme))
            }
        }
        .textFont(.style(.body))
        .accessibilityHidden(true)
    }

    private func label(_ state: SetupStepState) -> String {
        switch state {
        case .done: "done"
        case .current: "to do now"
        case .waiting: "later"
        case .optional: "optional"
        }
    }

    /// What is set up, on the right of a done row.
    private func value(_ step: SetupStep) -> String? {
        switch step {
        case .service, .firstChat: nil
        case .agent: agents.filter(isReady).map(\.label).joined(separator: ", ")
        case .project: "\(progress.facts.projectCount)"
        case .account: account?.profile?.email
        case .phone: "\(pairedDevices)"
        }
    }

    @ViewBuilder private func actions(_ step: SetupStep, _ state: SetupStepState) -> some View {
        switch step {
        case .service:
            // The error under the row carries Retry.
            EmptyView()
        case .agent:
            if state == .current {
                OnbButton("Check again", kind: .outline, size: .sm, busy: rechecking) { Task { await recheck() } }
                    .disabled(rechecking)
                    .accessibilityIdentifier("fd.onboarding.recheck")
            } else if agents.contains(where: { !isReady($0) }) {
                toggle(step, open: "Add", close: "Hide").accessibilityLabel(opened.contains(step) ? "Hide agents" : "Add an agent")
            }
        case .project:
            if state == .current {
                OnbButton("Find my projects", kind: .outline, size: .sm, busy: findingProjects) { findProjects() }
                    .disabled(findingProjects)
                    .help("Looks for folders in your Claude Code and Codex history, on this Mac.")
                OnbButton("Choose folder…", kind: .primary, size: .sm, busy: addingFolder) { chooseFolder() }
                    .disabled(addingFolder)
            } else if store.isConnected {
                Menu {
                    Button("Choose folder…") { chooseFolder() }
                    Button("Find my projects") { findProjects() }
                } label: { ControlTitle("Add") }
                .menuStyle(.borderlessButton).fixedSize().textFont(.style(.callout))
                .disabled(addingFolder || findingProjects)
                .accessibilityLabel("Add a project")
            }
        case .firstChat:
            if progress.isReadyToChat {
                OnbButton("Start a chat", kind: .primary, size: .sm) { finish(openChat: true) }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("fd.onboarding.startChat")
            }
        case .account:
            if state != .done { toggle(step, open: "Sign in", close: "Hide") }
            else if account?.isApproved == false { toggle(step, open: "Approve", close: "Hide") }
        case .phone:
            toggle(step, open: "Show code", close: "Hide code").disabled(!store.isConnected)
        }
    }

    private func toggle(_ step: SetupStep, open: String, close: String) -> some View {
        OnbButton(opened.contains(step) ? close : open, kind: .outline, size: .sm) {
            if opened.contains(step) { opened.remove(step) } else { opened.insert(step) }
        }
        .accessibilityIdentifier("fd.onboarding.open.\(step.rawValue)")
    }

    /// Under a row: what to do when something is missing.
    @ViewBuilder private func detail(_ step: SetupStep) -> some View {
        switch step {
        case .service:
            FInlineError("Fondation service is not running",
                         detail: "If Retry does not help, use Help > Report a Problem. The report includes the service log, with secrets removed.",
                         retry: { Task { await restartService() } })
                .disabled(restarting)
                .padding(.bottom, 12)
        case .agent:
            agentRows().padding(.bottom, 12)
        case .project:
            foundProjects()
        case .firstChat:
            EmptyView()
        case .account:
            WelcomeConnectSection().padding(.bottom, 16)
        case .phone:
            qr.padding(.bottom, 16)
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
            VStack(alignment: .leading, spacing: 8) {
                Text("Open Fondation on your iPhone or iPad, then scan this code.").textFont(.style(.body)).foregroundStyle(OnbColor.strong(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                if let p = store.pairingInfo {
                    Text("Fingerprint \(p.fingerprint)").textFont(.style(.callout).monospacedDigit()).foregroundStyle(OnbColor.muted(scheme))
                        .textSelection(.enabled)
                    OnbButton("Copy link", kind: .outline, size: .sm) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(p.uri, forType: .string)
                    }
                }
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

    private func findProjects() {
        opened.insert(.project) // the results stay in view once the step is done
        onFindProjects()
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
