import FondationKit
import SwiftUI

/// "Workspace" section of a bot's Settings tab (P4): the bot works in your session, or in a macOS
/// virtual machine of its own. In a VM: the VMs that are free or already this bot's, "New virtual
/// machine…", the VM's status and its actions (Start, Stop, Show window, Delete). A refusal shows
/// under the section; its text is chosen on the daemon's code (`BotVMAPIError.message`).
///
/// The bot page keeps its views when the sidebar switches bots, so the content is identified by
/// the bot: an answer that arrives after the switch lands in the old bot's discarded state.
struct BotWorkspaceSection: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot

    var body: some View {
        BotWorkspaceContent(store: store, bot: bot).id(bot.id)
    }
}

/// The Workspace section of one bot (`BotWorkspaceSection`).
private struct BotWorkspaceContent: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @Environment(\.colorScheme) private var scheme
    @Environment(\.botQuietFooters) private var quiet
    @State private var host: BotVMHost?
    @State private var vms: [BotVM] = []
    @State private var loaded = false
    /// "Virtual machine" picked while no VM is chosen yet (the bot still works in the session).
    @State private var wantsVM = false
    @State private var busy = false
    @State private var error: String?
    @State private var creating = false
    @State private var setupVMId: String?
    @State private var confirmDelete = false

    private var workspace: BotWorkspaceValue? { BotWorkspaceValue(bot.workspace) }
    private var boundVMId: String? {
        if case .vm(let id) = workspace { return id }
        return nil
    }
    private var boundVM: BotVM? { boundVMId.flatMap { id in vms.first { $0.id == id } } }
    private var inVM: Bool { boundVMId != nil || wantsVM }
    private var vmSupported: Bool { host?.supported == true }
    /// VMs this bot may pick: free, or already its own.
    private var choices: [BotVM] { vms.filter { $0.boundBotId == nil || $0.boundBotId == bot.id } }
    /// Why "Virtual machine" is off: the host's reason, or a fixed line when the host was not read.
    private var worksInDetail: String {
        guard loaded else { return "" }
        guard let host else { return BotWorkspaceTexts.unavailable }
        return host.supported ? "" : (host.reason ?? "")
    }

    var body: some View {
        // The VM warnings are row details and stay on the profile's Advanced page (`botQuietFooters`).
        SSection("Workspace", subtitle: quiet ? "" : "Where the bot clicks and types: your session, or a macOS virtual machine of its own.", gap: 32) {
            SRow("Works in", worksInDetail) {
                BotWorkspaceSegments(inVM: inVM, vmEnabled: vmSupported || boundVMId != nil, busy: busy) { pickVM in
                    choose(vm: pickVM)
                }
            }
            if inVM {
                SRow("Virtual machine", boundVMId == nil ? "Choose one, or make a new one." : "") {
                    vmMenu
                }
                if let id = boundVMId {
                    if let vm = boundVM {
                        statusBlock(vm)
                    } else if loaded {
                        SBlock { muted("This virtual machine no longer exists. Choose another one, or go back to the session.") }
                            .accessibilityLabel("Virtual machine \(id) no longer exists")
                    }
                }
            }
            if let error { SBlock { errorText(error) } }
        }
        .task(id: "\(store.baseURL.absoluteString)|\(bot.id)") { await poll() }
        .sheet(isPresented: $creating) {
            if let host {
                BotVMCreateSheet(store: store, host: host, onCreated: { vm in bind(vm.id, queued: true) }, onDone: { creating = false; Task { await refresh() } })
            }
        }
        .sheet(item: Binding(get: { setupVMId.map(BotVMSheetID.init) }, set: { setupVMId = $0?.id })) { item in
            BotVMSetupGuide(store: store, vmId: item.id) { setupVMId = nil; Task { await refresh() } }
                .padding(20)
                .frame(width: 520)
        }
        .confirmationDialog("Delete \(boundVM?.name ?? "this virtual machine")?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { deleteBound() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The bot goes back to working in your session. The virtual machine and its disk are deleted.")
        }
    }

    // MARK: VM menu and status

    private var vmMenu: some View {
        Menu {
            if choices.isEmpty { Text("No free virtual machine") }
            ForEach(choices) { vm in
                Button { bind(vm.id) } label: {
                    if vm.id == boundVMId { Label("\(vm.name) (\(vm.statusText))", systemImage: "checkmark") } else { Text("\(vm.name) (\(vm.statusText))") }
                }
                .disabled(!vm.allowsActions)
            }
            Divider()
            Button("New virtual machine…") { creating = true }
                .disabled(!vmSupported || host == nil)
        } label: {
            SDropdownLabel(text: boundVM?.name ?? (boundVMId == nil ? "Choose a VM" : "Missing VM"), width: 220)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .disabled(busy)
        .accessibilityLabel("Virtual machine")
    }

    @ViewBuilder
    private func statusBlock(_ vm: BotVM) -> some View {
        SBlock {
            HStack(alignment: .center, spacing: 10) {
                Circle().fill(BotVMLook.tint(vm, scheme)).frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.statusText).font(.system(size: 13, weight: .medium)).foregroundStyle(T3.fg(scheme))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    Text(BotVMLook.specLine(vm)).font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme))
                }
                Spacer(minLength: 12)
                if vm.allowsActions { actions(vm) }
            }
            .accessibilityElement(children: .contain)
            if let p = vm.progress, vm.state == .downloading || vm.state == .installing {
                ProgressView(value: min(max(p, 0), 1)).progressViewStyle(.linear).tint(T3.fg(scheme).opacity(0.7))
                    .accessibilityLabel("Install progress")
            }
            if vm.guestOutdated {
                BotVMNotice(text: BotVMSetupGuide.outdatedText)
            } else if vm.allowsActions, vm.needsSetup {
                HStack(spacing: 8) {
                    muted("The guest helper is not set up in this VM yet.")
                    Spacer()
                    SSmallButton("Set up", prominent: true) { setupVMId = vm.id }
                }
            }
        }
    }

    @ViewBuilder
    private func actions(_ vm: BotVM) -> some View {
        HStack(spacing: 6) {
            switch vm.state {
            case .stopped:
                SSmallButton("Start", icon: "play.fill") { act { await store.startBotVM(vm.id).map { _ in () } } }
            case .running, .starting:
                if vm.state == .running {
                    SSmallButton("Show window") { act { await store.showBotVM(vm.id) } }
                }
                SSmallButton("Stop", icon: "stop.fill") { act { await store.stopBotVM(vm.id).map { _ in () } } }
            case .created, .failed:
                if !vm.installed {
                    SSmallButton("Install macOS") { act { await store.installBotVM(vm.id, image: .latest).map { _ in () } } }
                } else if vm.state == .failed {
                    SSmallButton("Start", icon: "play.fill") { act { await store.startBotVM(vm.id).map { _ in () } } }
                }
            default:
                EmptyView()
            }
            // The helper deletes a VM only when it is created, stopped or failed.
            if vm.state == .created || vm.state == .stopped || vm.state == .failed {
                SSmallButton("Delete", destructive: true) { confirmDelete = true }
            }
        }
        .disabled(busy)
    }

    // MARK: Actions

    private func choose(vm pickVM: Bool) {
        error = nil
        if pickVM {
            wantsVM = true
        } else {
            wantsVM = false
            if boundVMId != nil { act { await store.setBotWorkspace(bot.id, .session) } }
        }
    }

    private func bind(_ vmId: String, queued: Bool = false) {
        guard vmId != boundVMId else { return }
        let work: @MainActor () async -> Result<Void, BotVMAPIError> = { await store.setBotWorkspace(bot.id, .vm(vmId)) }
        if queued { actWhenFree(work) } else { act(work) }
    }

    /// The daemon refuses to delete a bot's workspace: the bot goes back to the session first.
    private func deleteBound() {
        guard let id = boundVMId else { return }
        act {
            if case .failure(let e) = await store.setBotWorkspace(bot.id, .session) { return .failure(e) }
            if case .failure(let e) = await store.deleteBotVM(id) {
                // Never leave the bot in your session while its VM still exists.
                _ = await store.setBotWorkspace(bot.id, .vm(id))
                wantsVM = false
                return .failure(e)
            }
            // The segment shows what the daemon stored: Session.
            wantsVM = false
            return .success(())
        }
    }

    private func act(_ work: @escaping @MainActor () async -> Result<Void, BotVMAPIError>) {
        guard !busy else { return }
        run(work)
    }

    /// `act` that waits for the action in flight instead of being dropped (the bind of a VM made
    /// in the create sheet).
    private func actWhenFree(_ work: @escaping @MainActor () async -> Result<Void, BotVMAPIError>) {
        Task {
            while busy { try? await Task.sleep(for: .milliseconds(200)) }
            run(work)
        }
    }

    private func run(_ work: @escaping @MainActor () async -> Result<Void, BotVMAPIError>) {
        busy = true
        error = nil
        Task {
            if case .failure(let e) = await work() { error = e.message }
            await refresh()
            busy = false
        }
    }

    // MARK: Reading

    private func refresh() async {
        if host == nil { host = await store.botVMHost() }
        vms = await store.botVMs()
        loaded = true
    }

    /// Reads the VMs every 2 seconds while one changes state, every 10 seconds otherwise, and only
    /// while the bot works in a VM (or one is being picked).
    private func poll() async {
        host = nil
        vms = []
        loaded = false
        wantsVM = false
        await refresh()
        while !Task.isCancelled {
            let moving = vms.contains { BotVMLook.isMoving($0) }
            try? await Task.sleep(for: .seconds(moving ? 2 : 10))
            if Task.isCancelled { return }
            if host == nil { host = await store.botVMHost() }
            if inVM && !busy { vms = await store.botVMs() }
        }
    }

    private func muted(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func errorText(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Fixed texts of the Workspace section.
enum BotWorkspaceTexts {
    static let unavailable = "Virtual machines are not available right now."
}

/// Identifiable wrapper for `.sheet(item:)`.
struct BotVMSheetID: Identifiable {
    let id: String
}

/// "Session" / "Virtual machine": two segments, the second one can be off on its own (a Mac
/// without Apple silicon), which a system segmented picker cannot do.
struct BotWorkspaceSegments: View {
    let inVM: Bool
    let vmEnabled: Bool
    var busy = false
    let onPick: (Bool) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2) {
            segment("Session", selected: !inVM, enabled: true) { onPick(false) }
            segment("Virtual machine", selected: inVM, enabled: vmEnabled) { onPick(true) }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(T3.fg(scheme).opacity(0.06)))
        .disabled(busy)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Works in")
    }

    private func segment(_ title: String, selected: Bool, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: { if !selected { action() } }) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(selected ? T3.fg(scheme) : T3.textMuted(scheme))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? T3.fg(scheme).opacity(0.12) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A calm amber line (the guest helper is out of date).
struct BotVMNotice: View {
    let text: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(FondationPalette.amber)
                .frame(width: 24, height: 24)
                .background(Circle().fill(FondationPalette.amber.opacity(0.14)))
                .accessibilityHidden(true)
            Text(text).font(.system(size: 12.5)).foregroundStyle(T3.fg(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(T3.fg(scheme).opacity(0.045)))
    }
}

/// Shared looks of a VM row: dot color, spec line, and whether its state is changing.
enum BotVMLook {
    static func tint(_ vm: BotVM, _ scheme: ColorScheme) -> Color {
        switch vm.state {
        case .running: vm.guestConnected ? FondationPalette.doneGreen : FondationPalette.amber
        case .downloading, .installing, .starting, .stopping: FondationPalette.amber
        case .failed: FondationPalette.diffRed
        case .created, .stopped, .unknown: T3.textMuted(scheme)
        }
    }

    static func isMoving(_ vm: BotVM) -> Bool {
        switch vm.state {
        case .downloading, .installing, .starting, .stopping: true
        default: false
        }
    }

    /// "4 CPU · 8 GB memory · 80 GB disk".
    static func specLine(_ vm: BotVM) -> String {
        "\(vm.cpuCount) CPU · \(BotVMChoices.gbText(vm.memoryBytes)) memory · \(BotVMChoices.gbText(vm.diskBytes)) disk"
    }
}

/// Status of the bot's VM in the bot page's header ("VM: Running"), read every 5 seconds (2 while
/// it changes state). Nothing when the bot works in the session.
struct BotVMHeaderStatus: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @Environment(\.colorScheme) private var scheme
    @State private var vm: BotVM?

    private var vmId: String? {
        if case .vm(let id) = BotWorkspaceValue(bot.workspace) { return id }
        return nil
    }

    var body: some View {
        Group {
            if vmId != nil {
                HStack(spacing: 6) {
                    Text("·").foregroundStyle(T3.textDim(scheme))
                    if let vm {
                        Circle().fill(BotVMLook.tint(vm, scheme)).frame(width: 6, height: 6)
                    }
                    Text(verbatim: "VM: " + (vm?.statusText ?? "…"))
                        .font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
                }
            }
        }
        .task(id: "\(store.baseURL.absoluteString)|\(vmId ?? "")") {
            vm = nil
            guard let vmId else { return }
            while !Task.isCancelled {
                // A failed read keeps the last status shown.
                if let fresh = await store.botVM(vmId) { vm = fresh }
                let moving = vm.map(BotVMLook.isMoving) ?? false
                try? await Task.sleep(for: .seconds(moving ? 2 : 5))
            }
        }
    }
}
