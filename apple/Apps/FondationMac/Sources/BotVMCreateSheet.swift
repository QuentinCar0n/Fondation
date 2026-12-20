import AppKit
import FondationKit
import SwiftUI
import UniformTypeIdentifiers

/// "New virtual machine…" (P4): name, CPU, memory, disk and the macOS image, then "Create and
/// install". The sheet then shows the download and install, read every second (`botVM(id)`),
/// and once macOS is installed, the guided setup of the guest (`BotVMSetupGuide`). The VM is
/// handed to the caller as soon as it exists (`onCreated`), so the bot can work in it.
struct BotVMCreateSheet: View {
    @Bindable var store: FondationStoreViewModel
    let host: BotVMHost
    let onCreated: (BotVM) -> Void
    let onDone: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var name = BotVMSpec.defaultName
    @State private var cpu = 4
    @State private var memory: UInt64 = 0
    @State private var disk: UInt64 = 0
    @State private var image: BotVMImage = .latest
    @State private var busy = false
    @State private var error: String?
    /// The VM once created: the sheet then follows its install.
    @State private var vm: BotVM?

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if let vm, vm.installed, vm.state != .downloading, vm.state != .installing {
                BotVMSetupGuide(store: store, vmId: vm.id, onDone: onDone)
            } else if let vm {
                progress(vm)
            } else {
                form
            }
        }
        .padding(20)
        .frame(width: 520)
        .task(id: vm?.id) { await follow() }
    }

    // MARK: Form

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            header("New virtual machine", "A macOS virtual machine on this Mac where the bot works without touching your session.")
            SSection("Machine", gap: 0) {
                SRow("Name") {
                    STextField(placeholder: BotVMSpec.defaultName, text: $name, width: 220)
                        .accessibilityLabel("Name")
                }
                SRow("CPU", "Cores the VM may use, up to \(host.maxCpu).") {
                    SStepper(value: $cpu, range: BotVMChoices.cpuRange(host), label: "CPU")
                }
                SRow("Memory") {
                    SPicker(value: Binding(get: { String(memory) }, set: { memory = UInt64($0) ?? memory }),
                            options: BotVMChoices.memoryOptions(host).map { (String($0), BotVMChoices.gbText($0)) },
                            width: 120, label: "Memory")
                }
                SRow("Disk", "Space taken on this Mac as the VM fills it.") {
                    SPicker(value: Binding(get: { String(disk) }, set: { disk = UInt64($0) ?? disk }),
                            options: BotVMChoices.diskOptions(host).map { (String($0), BotVMChoices.gbText($0)) },
                            width: 120, label: "Disk")
                }
                SRow("macOS", imageDetail) {
                    imageMenu
                }
            }
            if let error { errorText(error) }
            HStack {
                Spacer()
                SButton("Cancel") { onDone() }
                    .keyboardShortcut(.cancelAction)
                SButton("Create and install", prominent: true) { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || trimmedName.isEmpty || memory == 0 || disk == 0)
            }
        }
        .onAppear(perform: setDefaults)
    }

    private var imageDetail: String {
        if case .file(let path) = image { return path }
        return "Downloaded from Apple, about 15 GB."
    }

    private var imageMenu: some View {
        Menu {
            Button { image = .latest } label: {
                if image == .latest { Label("Latest macOS", systemImage: "checkmark") } else { Text("Latest macOS") }
            }
            Button("Choose IPSW file…") { chooseIPSW() }
        } label: {
            SDropdownLabel(text: imageLabel, width: 180)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("macOS image")
    }

    private var imageLabel: String {
        if case .file(let path) = image { return URL(fileURLWithPath: path).lastPathComponent }
        return "Latest macOS"
    }

    private func chooseIPSW() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let ipsw = UTType(filenameExtension: "ipsw") { panel.allowedContentTypes = [ipsw] }
        panel.prompt = "Choose"
        panel.message = "Choose a macOS restore image (.ipsw)."
        if panel.runModal() == .OK, let url = panel.url { image = .file(url.path) }
    }

    private func setDefaults() {
        let spec = BotVMSpec.defaults(host)
        let range = BotVMChoices.cpuRange(host)
        cpu = min(max(spec.cpuCount, range.lowerBound), range.upperBound)
        if memory == 0 { memory = BotVMChoices.memoryOptions(host).contains(spec.memoryBytes) ? spec.memoryBytes : (BotVMChoices.memoryOptions(host).first ?? 0) }
        if disk == 0 { disk = BotVMChoices.diskOptions(host).contains(spec.diskBytes) ? spec.diskBytes : (BotVMChoices.diskOptions(host).first ?? 0) }
    }

    private func create() {
        guard !busy else { return }
        busy = true
        error = nil
        let spec = BotVMSpec(name: trimmedName, cpuCount: cpu, memoryBytes: memory, diskBytes: disk)
        let source = image
        Task {
            switch await store.createBotVM(spec) {
            case .failure(let e):
                error = e.message
            case .success(let created):
                onCreated(created)
                vm = created
                await install(created.id, source)
            }
            busy = false
        }
    }

    private func install(_ id: String, _ source: BotVMImage) async {
        switch await store.installBotVM(id, image: source) {
        case .failure(let e): error = e.message
        case .success(let v): vm = v
        }
    }

    // MARK: Progress

    private func progress(_ vm: BotVM) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            header(vm.name, "macOS downloads and installs in the virtual machine. You can close this window; it goes on.")
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle().fill(BotVMLook.tint(vm, scheme)).frame(width: 7, height: 7)
                    Text(vm.statusText).font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.fg(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                if vm.state == .downloading || vm.state == .installing || vm.state == .created {
                    if let p = vm.progress {
                        ProgressView(value: min(max(p, 0), 1)).progressViewStyle(.linear).tint(FStyle.fg(scheme).opacity(0.7))
                            .accessibilityLabel("Install progress")
                    } else {
                        ProgressView().progressViewStyle(.linear).tint(FStyle.fg(scheme).opacity(0.7))
                            .accessibilityLabel("Install progress")
                    }
                }
                Text(BotVMLook.specLine(vm)).font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(FStyle.fg(scheme).opacity(0.045)))
            .accessibilityElement(children: .combine)
            if let error { errorText(error) }
            HStack {
                Spacer()
                if vm.allowsActions, vm.state == .failed || (vm.state == .created && error != nil) {
                    SButton("Try again") {
                        busy = true
                        error = nil
                        let source = image
                        Task { await install(vm.id, source); busy = false }
                    }
                    .disabled(busy)
                }
                // Esc closes it; the install goes on.
                SButton("Close", prominent: true) { onDone() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    /// Reads the VM every second while its install runs.
    private func follow() async {
        guard let id = vm?.id else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { return }
            if let fresh = await store.botVM(id) { vm = fresh }
            if let vm, vm.installed, vm.state != .downloading, vm.state != .installing { return }
        }
    }

    private func header(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(FStyle.fg(scheme))
            Text(detail).font(SFont.ui(12.5)).foregroundStyle(SettingsColors.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func errorText(_ text: String) -> some View {
        Text(verbatim: text).font(SFont.ui(12.5)).foregroundStyle(FondationPalette.diffRed)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The sizes offered for a new VM. The host's default may not be one of `memoryChoicesGB` or
/// `diskChoicesGB` (an odd maximum, a default that is not a whole even GiB): it is then added in
/// its place, so the picker always shows the value that will be sent.
enum BotVMChoices {
    static let gib: UInt64 = 1 << 30

    /// From 2 to the host's maximum; a host allowing less shows its maximum only.
    static func cpuRange(_ host: BotVMHost) -> ClosedRange<Int> {
        let upper = max(1, host.maxCpu)
        return min(2, upper)...upper
    }

    static func memoryOptions(_ host: BotVMHost) -> [UInt64] {
        withDefault(host.memoryChoicesGB.map { UInt64($0) * gib }, host.defaultMemoryBytes)
    }

    static func diskOptions(_ host: BotVMHost) -> [UInt64] {
        let floor = host.minDiskBytes
        return withDefault(host.diskChoicesGB.map { UInt64($0) * gib }, host.defaultDiskBytes >= floor ? host.defaultDiskBytes : 0)
    }

    static func withDefault(_ options: [UInt64], _ value: UInt64) -> [UInt64] {
        guard value > 0, !options.contains(value) else { return options }
        return (options + [value]).sorted()
    }

    /// "8 GB", or "7.5 GB" for a size that is not a whole GiB.
    static func gbText(_ bytes: UInt64) -> String {
        if bytes % gib == 0 { return "\(bytes / gib) GB" }
        return String(format: "%.1f GB", Double(bytes) / Double(gib))
    }
}
