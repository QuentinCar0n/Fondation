import FondationKit
import SwiftUI

/// "Relaunch Mac app" and "Restart Fondation service" (FondationKit `HostRelaunchFlow`, daemon
/// route `POST /api/host/relaunch`). One flow for the whole app, so the progress survives
/// leaving the screen or closing the sheet.
@MainActor
enum MobileHostRelaunch {
    static let flow = HostRelaunchFlow()
}

/// Mac section of the Environments screen: app state ("Not running" with Open), "Relaunch Mac
/// app", and the advanced "Restart Fondation service", with confirmation, live progress and the
/// outcome. Also the content of the sheet opened from the reconnect pill.
struct MobileHostControlSection: View {
    @Bindable var store: FondationStoreViewModel
    var flow: HostRelaunchFlow = MobileHostRelaunch.flow
    /// Design renders: no status read on appear.
    var refreshes = true
    @State private var confirmApp = false
    @State private var confirmService = false
    @Environment(\.pageInfoHosted) private var infoHosted

    private var machine: String { store.environmentLabel }

    var body: some View {
        MSSection("Mac", footer: "Restarting the service pauses running agents. They resume after the restart.") {
            stateRow
            MSSeparator(icon: true)
            actionRow("Relaunch Mac app", icon: "arrow.clockwise",
                      id: "host.relaunch.app") { confirmApp = true }
            MSSeparator(icon: true)
            actionRow("Restart Fondation service", info: "Advanced. Use when the Mac stops answering.", icon: "arrow.triangle.2.circlepath",
                      id: "host.relaunch.service") { confirmService = true }
            if flow.step != .idle {
                MSSeparator(icon: true)
                MobileHostRelaunchProgressRow(flow: flow, machine: machine, live: refreshes)
            }
        }
        .task(id: store.isConnected) { if refreshes { await flow.refresh(base: store.baseURL) } }
        .confirmationDialog("Relaunch Fondation on \(machine)?", isPresented: $confirmApp, titleVisibility: .visible) {
            Button("Relaunch") { start(.app) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Fondation quits on the Mac and opens again. If it does not quit within 10 seconds, it is force quit.")
        }
        .confirmationDialog("Restart the Fondation service?", isPresented: $confirmService, titleVisibility: .visible) {
            Button("Restart Service", role: .destructive) { start(.daemon) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The service on \(machine) stops and starts again. Running agents pause, then resume. This device reconnects on its own.")
        }
        .haptic(trigger: flow.step) { _, new in
            switch new {
            case .done: .success
            case .failed: .error
            default: nil
            }
        }
    }

    private func start(_ target: HostRelaunchFlow.Target) {
        flow.start(target, base: store.baseURL) { [store] in store.retryConnectionNow() }
    }

    /// "Fondation app: Running", or "Not running" with Open, or unknown while the Mac is away.
    @ViewBuilder private var stateRow: some View {
        let s = flow.status
        let detail: String = {
            guard let s else { return store.isConnected ? "Checking…" : "Not reachable" }
            return s.appRunning ? "Running" : "Not running"
        }()
        MSRowLayout(icon: "macwindow", label: "Fondation app", detail: detail) {
            if flow.appNotRunning && !flow.isRunning {
                Button("Open") { start(.app) }
                    .textFont(MSType.body).fontWeight(.semibold)
                    .foregroundStyle(MStyle.primary)
                    .buttonStyle(.plain)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("host.app.open")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(flow.appNotRunning ? "Mac app not running" : "Fondation app, \(detail)")
        .accessibilityIdentifier("host.app.state")
    }

    /// `info` goes to the page's info button; without one (the sheet opened by a long press) it stays under the label.
    private func actionRow(_ label: String, info: String? = nil, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            MSRowLayout(icon: icon, label: label, description: infoHosted ? nil : info, disabled: flow.isRunning) { MSChevron() }
                .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .disabled(flow.isRunning)
        .accessibilityIdentifier(id)
        .pageInfoNote(PageInfoText.localized(label), infoHosted ? info.map(PageInfoText.localized) : nil)
    }
}

/// Progress, then outcome, of a relaunch. "OK" clears the outcome.
struct MobileHostRelaunchProgressRow: View {
    let flow: HostRelaunchFlow
    let machine: String
    /// False in design renders, which cannot draw a spinner.
    var live = true

    var body: some View {
        let (label, detail) = Self.text(flow.step, machine: machine, elapsed: flow.elapsed)
        MSRowLayout(icon: icon, label: label, description: detail) {
            if flow.isRunning {
                if live { ProgressView().controlSize(.small) }
            } else {
                Button("OK") { flow.reset() }.textFont(MSType.body).foregroundStyle(MStyle.primary).buttonStyle(.plain)
                    .frame(minWidth: 44, minHeight: 44)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("host.relaunch.progress")
    }

    private var icon: String? {
        switch flow.step {
        case .done: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        default: "hourglass"
        }
    }

    static func text(_ step: HostRelaunchFlow.Step, machine: String, elapsed: Int) -> (String, String?) {
        let secs = elapsed > 0 ? "\(elapsed) s" : nil
        switch step {
        case .idle: return ("", nil)
        case .requesting(.app): return ("Asking \(machine)…", nil)
        case .requesting(.daemon): return ("Asking \(machine)…", nil)
        case .quitting: return ("Quitting Fondation…", secs)
        case .forceKilling: return ("Force quitting Fondation…", "It did not quit in time.")
        case .opening: return ("Opening Fondation…", secs)
        case .waitingForApp: return ("Waiting for Fondation…", secs)
        case .restartingService: return ("Restarting the service…", secs)
        case .reconnecting: return ("Reconnecting to \(machine)…", secs)
        case .done(.app, let forced): return ("Fondation relaunched on \(machine)", forced ? "It was force quit first." : nil)
        case .done(.daemon, _): return ("Service restarted", "Connected to \(machine) again.")
        case .failed(.app, let m): return ("Could not relaunch Fondation", m)
        case .failed(.daemon, let m): return ("Could not restart the service", m)
        }
    }
}

/// Sheet with the Mac section, opened from the reconnect pill.
struct MobileHostActionsSheet: View {
    @Bindable var store: FondationStoreViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !store.isConnected {
                        MSNote("\(store.environmentLabel) is not answering.")
                            .pageInfoNote("", "If the Mac is awake, relaunching Fondation or its service often brings it back.")
                    }
                    MobileHostControlSection(store: store)
                }
                .padding(.horizontal, MSMetrics.hig.hPad)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .msPageInfo()
            .background(MStyle.screen.ignoresSafeArea())
            .navigationTitle(store.environmentLabel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.tint(MStyle.fg)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

extension View {
    /// Minimal hook for the connection pills (no visual change): a long press offers "Relaunch
    /// Mac app…" and "Restart Fondation service…", also as VoiceOver actions. Both open the
    /// Mac sheet, which asks for confirmation.
    func mobileHostActionsHook(store: FondationStoreViewModel) -> some View {
        modifier(MobileHostActionsHook(store: store))
    }
}

private struct MobileHostActionsHook: ViewModifier {
    let store: FondationStoreViewModel
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button { shown = true } label: { Label("Relaunch Mac app…", systemImage: "arrow.clockwise") }
                Button { shown = true } label: { Label("Restart Fondation service…", systemImage: "arrow.triangle.2.circlepath") }
            }
            .accessibilityAction(named: "Relaunch Mac app") { shown = true }
            .sheet(isPresented: $shown) { MobileHostActionsSheet(store: store) }
    }
}
