import AppKit
import Combine
import FondationKit
import SwiftUI

/// One permission Fondation Computer Helper needs, with its pane in System Settings.
enum BotPermissionRow: CaseIterable, Identifiable {
    case accessibility, screenRecording, inputMonitoring
    var id: Self { self }

    var title: String {
        switch self {
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen Recording"
        case .inputMonitoring: "Input Monitoring"
        }
    }

    var detail: String {
        switch self {
        case .accessibility: "Read and press buttons, menus and fields in other apps."
        case .screenRecording: "See the screen. Apps on the never-captured list stay hidden."
        case .inputMonitoring: "Notice when you take the mouse or keyboard, so the bot pauses. Without it, actions are refused."
        }
    }

    var settingsURL: URL? {
        let pane = switch self {
        case .accessibility: "Privacy_Accessibility"
        case .screenRecording: "Privacy_ScreenCapture"
        case .inputMonitoring: "Privacy_ListenEvent"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    /// True, false, or nil when the helper does not answer or does not report it.
    func granted(_ s: BotHelperStatus?) -> Bool? {
        guard let s, s.running else { return nil }
        switch self {
        case .accessibility: return s.accessibility
        case .screenRecording: return s.screenRecording
        case .inputMonitoring: return s.inputMonitoring
        }
    }

    /// The setup screen is shown before the first bot when the helper is not running or one
    /// permission is reported missing.
    static func needsSetup(_ s: BotHelperStatus?) -> Bool {
        guard let s, s.running else { return true }
        return allCases.contains { $0.granted(s) == false }
    }
}

/// Guided permissions screen (SPEC 8.1): the three permissions of Fondation Computer Helper,
/// each with its state and "Open Settings", and a Test that reads the Finder's accessibility tree
/// and takes one capture. The state is read again every 2 seconds while the sheet is open.
struct BotPermissionsSheet: View {
    @Bindable var store: FondationStoreViewModel
    var continueTitle = "Continue"
    let onContinue: () -> Void
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var status: BotHelperStatus?
    @State private var loaded = false
    @State private var testing = false
    @State private var test: BotHelperTestResult?
    @State private var testFailed = false
    private let poll = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var allGranted: Bool { BotPermissionRow.allCases.allSatisfy { $0.granted(status) == true } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Let bots use this Mac").font(.system(size: 16, weight: .semibold))
                Text("Bots see and drive the screen through Fondation Computer Helper. Allow it in System Settings, then run the test.")
                    .font(SFont.ui(12.5)).foregroundStyle(SettingsColors.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if loaded, status?.running != true {
                notice("Fondation Computer Helper is not running. Fondation tries to start it; if it stays off, open Fondation again.",
                       icon: "exclamationmark.triangle.fill", color: FondationPalette.amber)
            }
            VStack(spacing: 0) {
                ForEach(Array(BotPermissionRow.allCases.enumerated()), id: \.element) { i, row in
                    if i > 0 { Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1) }
                    permissionRow(row)
                }
            }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SettingsColors.card(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(SettingsColors.cardBorder(scheme), lineWidth: 1))
            testRow
            HStack {
                if !allGranted {
                    Text("You can finish this later from Settings > Bots.")
                        .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                }
                Spacer()
                SButton("Cancel") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                SButton(continueTitle, prominent: allGranted) { onContinue() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
        .task { await refresh() }
        .onReceive(poll) { _ in Task { await refresh() } }
    }

    private func permissionRow(_ row: BotPermissionRow) -> some View {
        let state = row.granted(status)
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: state == true ? "checkmark.circle.fill" : state == false ? "xmark.circle.fill" : "questionmark.circle")
                .font(.system(size: 16))
                .foregroundStyle(state == true ? FStyle.done : state == false ? FondationPalette.diffRed : SettingsColors.muted(scheme))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.title).font(SFont.ui(13.5, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                    Text(state == true ? "Allowed" : state == false ? "Not allowed" : "Unknown")
                        .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                }
                Text(row.detail).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if state != true, let url = row.settingsURL {
                SSmallButton("Open Settings", icon: "gearshape") { NSWorkspace.shared.open(url) }
                    .help("Open \(row.title) in Privacy & Security")
                    .accessibilityLabel("Open \(row.title) settings")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(row.title), \(state == true ? "allowed" : state == false ? "not allowed" : "unknown")")
    }

    private var testRow: some View {
        HStack(alignment: .center, spacing: 10) {
            SSmallButton(testing ? "Testing…" : "Test", icon: "checkmark.seal") { runTest() }
                .disabled(testing)
                .help("Reads the Finder's controls and takes one capture")
            Group {
                if let test {
                    Text(Self.testSummary(test))
                        .foregroundStyle(test.axOk && test.screenshotOk ? FStyle.done : FondationPalette.diffRed)
                } else if testFailed {
                    Text("The helper did not answer.").foregroundStyle(FondationPalette.diffRed)
                } else {
                    Text("Reads the Finder's controls and takes one capture to confirm.").foregroundStyle(SettingsColors.muted(scheme))
                }
            }
            .font(SFont.ui(12.5))
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    static func testSummary(_ t: BotHelperTestResult) -> String {
        let ax = t.axOk ? "Read \(t.nodes) controls in the Finder." : "Could not read the Finder's controls (Accessibility)."
        let shot = t.screenshotOk ? "Took a \(t.width) px capture." : "Could not take a capture (Screen Recording)."
        return ax + " " + shot
    }

    private func notice(_ text: String, icon: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text).font(SFont.ui(12.5)).foregroundStyle(SettingsColors.strong(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(color.opacity(0.1)))
    }

    private func refresh() async {
        let s = await store.botHelperStatus()
        status = s
        loaded = true
        if s?.running != true { ComputerHelperLauncher.launchIfBundled() }
    }

    private func runTest() {
        testing = true
        testFailed = false
        Task {
            let r = await store.botHelperTest()
            test = r
            testFailed = r == nil
            testing = false
            await refresh()
        }
    }
}
