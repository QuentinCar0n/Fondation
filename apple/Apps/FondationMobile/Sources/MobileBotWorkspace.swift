import FondationKit
import SwiftUI

// [bots] P4 on iPhone and iPad, same behavior as the Mac (BotWorkspaceSection.swift,
// BotVMCreateSheet.swift): the "Workspace" section of a bot's settings (session or virtual
// machine), the VM's status and actions, and the creation sheet (latest macOS only). The guided
// setup of the guest needs the VM's window, so it is done on the Mac. A refusal shows its
// `BotVMAPIError.message`, chosen on the daemon's code.

/// "Workspace" section of a bot's Settings tab, identified by its bot (an answer that arrives
/// after a switch to another bot lands in the old bot's discarded state).
struct MobileBotWorkspaceSection: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot

    static let setupOnMac = "Finish the VM setup on your Mac: open this bot, Settings, Workspace."
    static let outdatedText = "The guest helper is out of date. Run Install Fondation Guest.command again in the VM."

    var body: some View {
        MobileBotWorkspaceContent(store: store, bot: bot).id(bot.id)
    }
}

/// The Workspace section of one bot (`MobileBotWorkspaceSection`).
private struct MobileBotWorkspaceContent: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var host: BotVMHost?
    @State private var vms: [BotVM] = []
    @State private var loaded = false
    @State private var wantsVM = false
    @State private var busy = false
    @State private var error: String?
    @State private var creating = false
    @State private var confirmDelete = false

    private var boundVMId: String? {
        if case .vm(let id) = BotWorkspaceValue(bot.workspace) { return id }
        return nil
    }
    private var boundVM: BotVM? { boundVMId.flatMap { id in vms.first { $0.id == id } } }
    private var inVM: Bool { boundVMId != nil || wantsVM }
    private var vmSupported: Bool { host?.supported == true }
    private var choices: [BotVM] { vms.filter { $0.boundBotId == nil || $0.boundBotId == bot.id } }

    @Environment(\.mobileBotQuietFooters) private var quiet

    /// The VM warnings stay on the iPhone; the explanation does not (`mobileBotQuietFooters`).
    private var footer: String? {
        if loaded, host == nil { return "Virtual machines are not available right now." }
        if let host, !host.supported, let reason = host.reason, !reason.isEmpty { return reason }
        return quiet ? nil : "Where the bot clicks and types: your Mac's session, or a macOS virtual machine of its own."
    }

    var body: some View {
        MSSection("Workspace", footer: footer) {
            MobileBotWorkspaceSegments(inVM: inVM, vmEnabled: vmSupported || boundVMId != nil, busy: busy) { choose(vm: $0) }
            if inVM {
                MSSeparator()
                vmMenu
                if boundVMId != nil {
                    MSSeparator()
                    if let vm = boundVM {
                        status(vm)
                    } else if loaded {
                        note("This virtual machine no longer exists. Choose another one, or go back to the session.")
                    }
                }
            }
            if let error { errorText(error) }
        }
        .task(id: "\(store.baseURL.absoluteString)|\(bot.id)") { await poll() }
        .sheet(isPresented: $creating) {
            if let host {
                MobileBotVMCreateSheet(store: store, host: host, onCreated: { bind($0.id, queued: true) }) {
                    creating = false
                    Task { await refresh() }
                }
            }
        }
        .confirmationDialog("Delete \(boundVM?.name ?? "this virtual machine")?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { deleteBound() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The bot goes back to working in your session. The virtual machine and its disk are deleted.")
        }
    }

    private var vmMenu: some View {
        Menu {
            if choices.isEmpty { Text("No free virtual machine") }
            ForEach(choices) { vm in
                Button { bind(vm.id) } label: {
                    if vm.id == boundVMId {
                        Label("\(vm.name) (\(vm.statusText))", systemImage: "checkmark")
                    } else {
                        Text("\(vm.name) (\(vm.statusText))")
                    }
                }
                .disabled(!vm.allowsActions)
            }
            Divider()
            Button("New virtual machine…") { creating = true }
                .disabled(!vmSupported)
        } label: {
            MSRowLayout(label: "Virtual machine", detail: boundVM?.name ?? (boundVMId == nil ? "Choose" : "Missing")) {
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.chevron)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .disabled(busy)
        .accessibilityLabel("Virtual machine, \(boundVM?.name ?? "none")")
    }

    @ViewBuilder
    private func status(_ vm: BotVM) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Circle().fill(MobileBotVMLook.tint(vm)).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.statusText).font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(MobileBotVMLook.specLine(vm)).font(MSType.caption).foregroundStyle(T3M.muted)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            if let p = vm.progress, vm.state == .downloading || vm.state == .installing {
                ProgressView(value: min(max(p, 0), 1)).tint(T3M.fg.opacity(0.7))
                    .accessibilityLabel("Install progress")
            }
            if vm.guestOutdated {
                MobileBotVMNotice(text: MobileBotWorkspaceSection.outdatedText)
            } else if vm.needsSetup {
                MobileBotVMNotice(text: MobileBotWorkspaceSection.setupOnMac, symbol: "macbook")
            }
            if vm.allowsActions { actions(vm) }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    @ViewBuilder
    private func actions(_ vm: BotVM) -> some View {
        HStack(spacing: 8) {
            switch vm.state {
            case .stopped:
                MobileBotPillButton(title: "Start", icon: "play.fill", prominent: true, disabled: busy) {
                    act { await store.startBotVM(vm.id).map { _ in () } }
                }
            case .running, .starting:
                MobileBotPillButton(title: "Stop", icon: "stop.fill", disabled: busy) {
                    act { await store.stopBotVM(vm.id).map { _ in () } }
                }
            case .created, .failed:
                if !vm.installed {
                    MobileBotPillButton(title: "Install macOS", prominent: true, disabled: busy) {
                        act { await store.installBotVM(vm.id, image: .latest).map { _ in () } }
                    }
                } else if vm.state == .failed {
                    MobileBotPillButton(title: "Start", icon: "play.fill", prominent: true, disabled: busy) {
                        act { await store.startBotVM(vm.id).map { _ in () } }
                    }
                }
            default:
                EmptyView()
            }
            Spacer(minLength: 0)
            // The helper deletes a VM only when it is created, stopped or failed.
            if vm.state == .created || vm.state == .stopped || vm.state == .failed {
                Button(role: .destructive) { confirmDelete = true } label: {
                    Text("Delete").font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.danger)
                        .padding(.horizontal, 6).frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }
        }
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

    private func refresh() async {
        if host == nil { host = await store.botVMHost() }
        vms = await store.botVMs()
        loaded = true
    }

    /// Every 2 seconds while a VM changes state, every 10 seconds otherwise, only in VM mode.
    private func poll() async {
        host = nil
        vms = []
        loaded = false
        wantsVM = false
        await refresh()
        while !Task.isCancelled {
            let moving = vms.contains { MobileBotVMLook.isMoving($0) }
            try? await Task.sleep(for: .seconds(moving ? 2 : 10))
            if Task.isCancelled { return }
            if host == nil { host = await store.botVMHost() }
            if inVM && !busy { vms = await store.botVMs() }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(MSType.footnote).foregroundStyle(T3M.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func errorText(_ text: String) -> some View {
        Text(verbatim: text).font(.footnote).foregroundStyle(FondationPalette.diffRed)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 10)
    }
}

/// "Session" / "Virtual machine", full width; the second segment can be off on its own.
struct MobileBotWorkspaceSegments: View {
    let inVM: Bool
    let vmEnabled: Bool
    var busy = false
    let onPick: (Bool) -> Void

    var body: some View {
        HStack(spacing: 3) {
            segment("Session", selected: !inVM, enabled: true) { onPick(false) }
            segment("Virtual machine", selected: inVM, enabled: vmEnabled) { onPick(true) }
        }
        .padding(3)
        .background(Capsule().fill(T3M.fg.opacity(0.07)))
        .padding(.horizontal, 12).padding(.vertical, 10)
        .disabled(busy)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Works in")
    }

    private func segment(_ title: String, selected: Bool, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: { if !selected { action() } }) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(selected ? T3M.fg : T3M.muted)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Capsule().fill(selected ? T3M.fg.opacity(0.14) : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A calm line with an amber icon (setup to finish on the Mac, guest helper out of date).
struct MobileBotVMNotice: View {
    let text: String
    var symbol = "exclamationmark.triangle.fill"

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(T3M.warning)
                .frame(width: 28, height: 28)
                .background(Circle().fill(T3M.warning.opacity(0.14)))
                .accessibilityHidden(true)
            Text(text).font(MSType.footnote).foregroundStyle(T3M.fg)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(T3M.fg.opacity(0.05)))
    }
}

/// Shared looks of a VM: dot color, spec line, and whether its state is changing.
enum MobileBotVMLook {
    static func tint(_ vm: BotVM) -> Color {
        switch vm.state {
        case .running: vm.guestConnected ? T3M.emerald : T3M.warning
        case .downloading, .installing, .starting, .stopping: T3M.warning
        case .failed: T3M.danger
        case .created, .stopped, .unknown: T3M.muted
        }
    }

    static func isMoving(_ vm: BotVM) -> Bool {
        switch vm.state {
        case .downloading, .installing, .starting, .stopping: true
        default: false
        }
    }

    static func specLine(_ vm: BotVM) -> String {
        "\(vm.cpuCount) CPU · \(MobileBotVMChoices.gbText(vm.memoryBytes)) memory · \(MobileBotVMChoices.gbText(vm.diskBytes)) disk"
    }
}

/// The sizes offered for a new VM; the host's default is added when it is not one of the choices
/// (same rule as the Mac's `BotVMChoices`).
enum MobileBotVMChoices {
    static let gib: UInt64 = 1 << 30

    static func cpuRange(_ host: BotVMHost) -> ClosedRange<Int> {
        let upper = max(1, host.maxCpu)
        return min(2, upper)...upper
    }

    static func memoryOptions(_ host: BotVMHost) -> [UInt64] {
        withDefault(host.memoryChoicesGB.map { UInt64($0) * gib }, host.defaultMemoryBytes)
    }

    static func diskOptions(_ host: BotVMHost) -> [UInt64] {
        withDefault(host.diskChoicesGB.map { UInt64($0) * gib }, host.defaultDiskBytes >= host.minDiskBytes ? host.defaultDiskBytes : 0)
    }

    static func withDefault(_ options: [UInt64], _ value: UInt64) -> [UInt64] {
        guard value > 0, !options.contains(value) else { return options }
        return (options + [value]).sorted()
    }

    static func gbText(_ bytes: UInt64) -> String {
        if bytes % gib == 0 { return "\(bytes / gib) GB" }
        return String(format: "%.1f GB", Double(bytes) / Double(gib))
    }
}

/// "New virtual machine…" on iPhone and iPad: name, CPU, memory, disk, latest macOS, then the
/// download and install read every second. Once installed, the setup is finished on the Mac.
struct MobileBotVMCreateSheet: View {
    @Bindable var store: FondationStoreViewModel
    let host: BotVMHost
    let onCreated: (BotVM) -> Void
    let onDone: () -> Void
    @State private var name = BotVMSpec.defaultName
    @State private var cpu = 4
    @State private var memory: UInt64 = 0
    @State private var disk: UInt64 = 0
    @State private var busy = false
    @State private var error: String?
    @State private var vm: BotVM?
    @FocusState private var nameFocused: Bool

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            MSPage(spacing: 18) {
                if let vm { progress(vm) } else { form }
                if let error {
                    Text(verbatim: error).font(.footnote).foregroundStyle(FondationPalette.diffRed)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                }
            }
            .navigationTitle(vm?.name ?? "New virtual machine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if vm == nil {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { onDone() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Create and install") { create() }
                            .disabled(busy || trimmedName.isEmpty || memory == 0 || disk == 0)
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) { Button(isInstalled ? "Done" : "Close") { onDone() } }
                }
            }
        }
        .onAppear(perform: setDefaults)
        .task(id: vm?.id) { await follow() }
    }

    private var isInstalled: Bool {
        guard let vm else { return false }
        return vm.installed && vm.state != .downloading && vm.state != .installing
    }

    private var form: some View {
        Group {
            MSSection("Machine") {
                row("Name") {
                    TextField(BotVMSpec.defaultName, text: $name)
                        .focused($nameFocused)
                        .submitLabel(.done)
                        .multilineTextAlignment(.trailing)
                }
                MSSeparator()
                row("CPU", detail: "Up to \(host.maxCpu)") {
                    Stepper("\(cpu)", value: $cpu, in: MobileBotVMChoices.cpuRange(host))
                        .fixedSize()
                        .accessibilityLabel("CPU, \(cpu)")
                }
                MSSeparator()
                sizeRow("Memory", value: $memory, options: MobileBotVMChoices.memoryOptions(host))
                MSSeparator()
                sizeRow("Disk", value: $disk, options: MobileBotVMChoices.diskOptions(host))
            }
            MSSection("macOS", footer: "Your Mac downloads it from Apple, about 15 GB. To install from a file, use the Mac.") {
                MSChoice(label: "Latest macOS", selected: true) {}
            }
        }
    }

    private func row<F: View>(_ label: String, detail: String? = nil, @ViewBuilder field: () -> F) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(MSType.body).foregroundStyle(T3M.fg)
                if let detail { Text(detail).font(MSType.footnote).foregroundStyle(T3M.muted) }
            }
            Spacer(minLength: 8)
            field().font(MSType.body).foregroundStyle(T3M.fg)
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .frame(minHeight: 44)
    }

    private func sizeRow(_ label: String, value: Binding<UInt64>, options: [UInt64]) -> some View {
        Menu {
            ForEach(options, id: \.self) { o in
                Button { value.wrappedValue = o } label: {
                    if o == value.wrappedValue { Label(MobileBotVMChoices.gbText(o), systemImage: "checkmark") } else { Text(MobileBotVMChoices.gbText(o)) }
                }
            }
        } label: {
            MSRowLayout(label: label, detail: value.wrappedValue == 0 ? "None" : MobileBotVMChoices.gbText(value.wrappedValue)) {
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.chevron)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .accessibilityLabel("\(label), \(MobileBotVMChoices.gbText(value.wrappedValue))")
    }

    @ViewBuilder
    private func progress(_ vm: BotVM) -> some View {
        MSSection(footer: isInstalled ? nil : "macOS downloads and installs on your Mac. You can close this; it goes on.") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Circle().fill(MobileBotVMLook.tint(vm)).frame(width: 8, height: 8)
                    Text(vm.statusText).font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                if !isInstalled, vm.state == .downloading || vm.state == .installing || vm.state == .created {
                    if let p = vm.progress {
                        ProgressView(value: min(max(p, 0), 1)).tint(T3M.fg.opacity(0.7))
                            .accessibilityLabel("Install progress")
                    } else {
                        ProgressView().progressViewStyle(.linear).tint(T3M.fg.opacity(0.7))
                            .accessibilityLabel("Install progress")
                    }
                }
                Text(MobileBotVMLook.specLine(vm)).font(MSType.caption).foregroundStyle(T3M.muted)
                if vm.guestOutdated {
                    MobileBotVMNotice(text: MobileBotWorkspaceSection.outdatedText)
                } else if vm.needsSetup {
                    MobileBotVMNotice(text: MobileBotWorkspaceSection.setupOnMac, symbol: "macbook")
                }
                if vm.allowsActions, vm.state == .failed || (vm.state == .created && error != nil) {
                    MobileBotPillButton(title: "Try again", icon: "arrow.clockwise", prominent: true, disabled: busy) {
                        busy = true
                        error = nil
                        Task { await install(vm.id); busy = false }
                    }
                }
            }
            .padding(16)
            .accessibilityElement(children: .contain)
        }
    }

    private func setDefaults() {
        guard memory == 0 else { return }
        let spec = BotVMSpec.defaults(host)
        let range = MobileBotVMChoices.cpuRange(host)
        cpu = min(max(spec.cpuCount, range.lowerBound), range.upperBound)
        let mem = MobileBotVMChoices.memoryOptions(host)
        memory = mem.contains(spec.memoryBytes) ? spec.memoryBytes : (mem.first ?? 0)
        let dsk = MobileBotVMChoices.diskOptions(host)
        disk = dsk.contains(spec.diskBytes) ? spec.diskBytes : (dsk.first ?? 0)
    }

    private func create() {
        guard !busy else { return }
        nameFocused = false
        busy = true
        error = nil
        let spec = BotVMSpec(name: trimmedName, cpuCount: cpu, memoryBytes: memory, diskBytes: disk)
        Task {
            switch await store.createBotVM(spec) {
            case .failure(let e):
                error = e.message
            case .success(let created):
                onCreated(created)
                vm = created
                await install(created.id)
            }
            busy = false
        }
    }

    private func install(_ id: String) async {
        switch await store.installBotVM(id, image: .latest) {
        case .failure(let e): error = e.message
        case .success(let v): vm = v
        }
    }

    private func follow() async {
        guard let id = vm?.id else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { return }
            if let fresh = await store.botVM(id) { vm = fresh }
            if isInstalled { return }
        }
    }
}
