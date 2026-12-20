import FondationKit
import SwiftUI

/// Guided setup of the guest in a bot's VM (P4), once per VM: the steps to follow in the VM's
/// window, and live checks read every second (`botVM(id)`): guest connected, Accessibility, Screen
/// Recording, Input Monitoring. "Done" turns on once the guest helper is ready (`guestReady`).
struct BotVMSetupGuide: View {
    @Bindable var store: FondationStoreViewModel
    let vmId: String
    let onDone: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var vm: BotVM?
    @State private var loaded = false
    @State private var busy = false
    @State private var error: String?
    /// "Open the VM window" in flight (it may wait for the VM to boot): cancelled when the guide
    /// closes, so no window opens after "Later".
    @State private var openTask: Task<Void, Never>?

    static let steps = [
        "Finish Setup Assistant: create a user account. You can skip signing in with an Apple Account.",
        "In System Settings of the VM, turn on automatic login, set screen lock and sleep to Never, and keep FileVault off.",
        "In the VM, open Finder > My Shared Files > Fondation and double-click Install Fondation Guest.command.",
        "Allow Accessibility, Screen Recording and Input Monitoring for FondationComputerHelper when the VM asks.",
    ]
    static let outdatedText = "The guest helper is out of date. Run Install Fondation Guest.command again in the VM."

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Set up \(vm?.name ?? "the virtual machine")").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(FStyle.fg(scheme))
                Text("Once per virtual machine. Follow these steps in its window; the checks below turn on by themselves.")
                    .font(SFont.ui(12.5)).foregroundStyle(SettingsColors.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let vm, vm.guestOutdated { BotVMNotice(text: Self.outdatedText) }
            if loaded, vm == nil {
                Text("Could not read this virtual machine.").font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
            }
            VStack(alignment: .leading, spacing: 12) {
                step(1) {
                    SSmallButton("Open the VM window", icon: "macwindow", prominent: !(vm?.guestConnected ?? false)) { openWindow() }
                        .disabled(busy || vm?.allowsActions != true)
                }
                ForEach(Array(Self.steps.enumerated()), id: \.offset) { i, text in
                    step(i + 2) {
                        Text(text).font(.system(size: 13)).foregroundStyle(FStyle.fg(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(FStyle.fg(scheme).opacity(0.045)))
            checks
            if let error {
                Text(verbatim: error).font(SFont.ui(12.5)).foregroundStyle(FondationPalette.diffRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                SButton("Later") {
                    openTask?.cancel()
                    onDone()
                }
                    .keyboardShortcut(.cancelAction)
                SButton("Done", prominent: vm?.guestReady == true) { onDone() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(vm?.guestReady != true)
            }
        }
        .task(id: vmId) { await poll() }
        .onDisappear { openTask?.cancel() }
    }

    // MARK: Checks

    private var checks: some View {
        VStack(alignment: .leading, spacing: 8) {
            check("Guest connected", vm?.guestConnected == true)
            check("Accessibility", vm?.accessibility == true)
            check("Screen Recording", vm?.screenRecording == true)
            // An older guest helper never reports Input Monitoring: no row for it once connected.
            if !(vm?.guestConnected == true && vm?.inputMonitoring == nil) {
                check("Input Monitoring", vm?.inputMonitoring == true)
            }
        }
        .padding(.horizontal, 4)
    }

    private func check(_ title: String, _ on: Bool) -> some View {
        HStack(spacing: 9) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(on ? FondationPalette.doneGreen : FStyle.textMuted(scheme).opacity(0.7))
                .contentTransition(.symbolEffect(.replace))
            Text(title).font(.system(size: 13, weight: on ? .medium : .regular))
                .foregroundStyle(on ? FStyle.fg(scheme) : FStyle.textMuted(scheme))
        }
        .animation(.easeOut(duration: 0.2), value: on)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(on ? "done" : "not yet")")
    }

    private func step<Content: View>(_ n: Int, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n)")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(FStyle.textMuted(scheme))
                .frame(width: 20, height: 20)
                .background(Circle().fill(FStyle.fg(scheme).opacity(0.08)))
                .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 4 }
                .accessibilityLabel("Step \(n)")
            content()
            Spacer(minLength: 0)
        }
    }

    // MARK: Actions

    /// Starts the VM first when it is not running: its window only exists then.
    private func openWindow() {
        guard let vm, vm.allowsActions, !busy else { return }
        busy = true
        error = nil
        openTask = Task {
            var failure: BotVMAPIError?
            if vm.state != .running {
                if case .failure(let e) = await store.startBotVM(vm.id) { failure = e }
                // The window exists once the VM runs: wait for it, up to a minute.
                var tries = 0
                while failure == nil, tries < 60, !Task.isCancelled {
                    if let fresh = await store.botVM(vm.id) {
                        self.vm = fresh
                        if fresh.state == .running { break }
                        if fresh.state == .failed || !fresh.allowsActions { break }
                    }
                    tries += 1
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            if Task.isCancelled { busy = false; return }
            if failure == nil, case .failure(let e) = await store.showBotVM(vm.id) { failure = e }
            error = failure?.message
            busy = false
        }
    }

    private func poll() async {
        vm = nil
        loaded = false
        while !Task.isCancelled {
            // A failed read keeps the last state shown.
            if let fresh = await store.botVM(vmId) { vm = fresh }
            loaded = true
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
