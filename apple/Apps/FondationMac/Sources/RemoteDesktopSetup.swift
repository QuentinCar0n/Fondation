import AppKit
import FondationJumpspace
import FondationKit
import SwiftUI
import UniformTypeIdentifiers

// Guided setup of Fondation Computer Helper's permissions for remote desktop (Settings > Remote
// desktop). The page starts the helper itself, so the state is always known, and reads it every
// 1.5 s while the page or the sheet is visible. "Set up" walks the missing permissions one by
// one: the helper shows its own system prompt (macOS keeps them per binary), System Settings
// opens on the exact pane, and the helper's icon can be dragged into the list when it is not
// there. Screen Recording applies after a relaunch of the helper, done here. A permission still
// off after the person came back is most likely an old entry (a reinstall signed differently):
// the sheet says how to fix it. State logic: `HelperPermissionSetup` (FondationJumpspace).

/// Shared by the Remote desktop section and its sheet, and opened by "Show on Mac" from a device.
@Observable @MainActor
final class RemoteDesktopSetupController {
    static let shared = RemoteDesktopSetupController()

    private(set) var setup = HelperPermissionSetup()
    private(set) var now = Date()
    /// Shown once the helper was restarted for Screen Recording.
    private(set) var relaunchedForScreenRecording = false
    var sheetShown = false

    @ObservationIgnored private weak var store: FondationStoreViewModel?
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var visible = 0
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    @ObservationIgnored private var relaunching = false
    /// The walk started with "Set up": the next permission is asked by itself once one is granted.
    @ObservationIgnored private var walking = false
    @ObservationIgnored private var lastNext: HelperSetupPermission?

    var helperBundled: Bool { ComputerHelperLauncher.bundledURL != nil }

    /// A page or the sheet appeared. Reads start, the helper is started if it does not run.
    func appear(_ store: FondationStoreViewModel) {
        self.store = store
        visible += 1
        if activeObserver == nil {
            activeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { RemoteDesktopSetupController.shared.cameBack() }
            }
        }
        guard poll == nil else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
    }

    func disappear() {
        visible = max(0, visible - 1)
        guard visible == 0 else { return }
        poll?.cancel()
        poll = nil
        walking = false
    }

    /// "Set up": opens the sheet and asks for the first missing permission.
    func startSetup() {
        sheetShown = true
        walking = true
        if let p = setup.next(now: Date()) { ask(p) }
    }

    /// "Show on Mac" from the iPhone or iPad: the sheet in front, without asking yet (the person
    /// may be away from the Mac; the first click asks).
    func showFromDevice() {
        NSApp.activate(ignoringOtherApps: true)
        sheetShown = true
    }

    /// The helper's own prompt, then System Settings on the pane a moment later (the prompt
    /// adds the helper to the list first).
    func ask(_ p: HelperSetupPermission) {
        setup.asked(p)
        lastNext = p
        ComputerHelperLauncher.requestPermission(p.helperArgument)
        Task {
            try? await Task.sleep(for: .milliseconds(900))
            openSettings(p)
        }
    }

    func openSettings(_ p: HelperSetupPermission) {
        if setup.askedAt[p] == nil { setup.asked(p) }
        if let url = p.settingsURL { NSWorkspace.shared.open(url) }
    }

    func revealHelper() {
        guard let url = ComputerHelperLauncher.bundledURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func retryHelper() {
        Task { await ComputerHelperLauncher.relaunch() }
    }

    private func cameBack() {
        guard visible > 0 else { return }
        setup.returned()
        Task { await refresh() }
    }

    func refresh() async {
        guard let store else { return }
        if let s = await store.botHelperStatus(), s.running {
            setup.update(running: true, screenRecording: s.screenRecording, accessibility: s.accessibility)
        } else if let d = await store.desktopStatus(), d.helper == "connected", let p = d.permissions {
            // A daemon without the bots helper route: the remote desktop link reports both.
            setup.update(running: true, screenRecording: p.screenRecording, accessibility: p.accessibility)
        } else {
            setup.update(running: false, screenRecording: nil, accessibility: nil)
            ComputerHelperLauncher.launchIfBundled()
        }
        now = Date()
        if setup.needsRelaunch(now: now), !relaunching {
            relaunching = true
            setup.relaunched(.screenRecording)
            relaunchedForScreenRecording = true
            await ComputerHelperLauncher.relaunch()
            relaunching = false
        }
        // The walk goes on by itself: the step just done is granted, ask for the next one.
        let next = setup.next(now: now)
        if walking, sheetShown, let next, next != lastNext, let last = lastNext,
           setup.state(last, now: now) == .granted {
            ask(next)
        }
        if next == nil { walking = false }
    }
}

// MARK: - Section rows

/// The headline row of Settings > Remote desktop and one row per permission.
struct RemoteDesktopSetupRows: View {
    let setup: HelperPermissionSetup
    let now: Date
    let helperBundled: Bool
    let onSetUp: () -> Void
    let onRetry: () -> Void

    var body: some View {
        let summary = setup.summary(now: now)
        SRow(summary.title, Self.detail(summary, setup: setup, now: now, bundled: helperBundled),
             info: "Fondation Computer Helper can show this Mac's screen and use the pointer and keyboard for your iPhone and iPad.") {
            switch summary {
            case .ready:
                RemoteDesktopSetupIcon(state: .granted)
            case .left:
                SButton("Set up", prominent: true, action: onSetUp)
                    .accessibilityHint("Walks you through the permissions in System Settings")
            case .helperOff:
                if helperBundled { SButton("Try again", action: onRetry) }
            case .checking:
                ProgressView().controlSize(.small).accessibilityLabel("Checking")
            }
        }
        if summary != .ready {
            ForEach(HelperSetupPermission.allCases) { p in
                let state = setup.state(p, now: now)
                SRow(p.title, info: p.detail) {
                    HStack(spacing: 6) {
                        RemoteDesktopSetupIcon(state: state)
                        SMuted(RemoteDesktopSetupIcon.label(state))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    static func detail(_ summary: HelperSetupSummary, setup: HelperPermissionSetup, now: Date, bundled: Bool) -> String {
        switch summary {
        case .ready:
            return ""
        case .checking:
            return "Starting Fondation Computer Helper to read its permissions."
        case .helperOff:
            return bundled
                ? "Fondation could not start it. Try again, or reinstall Fondation if this persists."
                : "This copy of Fondation does not include Fondation Computer Helper."
        case .left:
            let names = setup.missing(now: now).map(\.title)
            let list = names.count == 2 ? "\(names[0]) and \(names[1])" : names.joined()
            return "\(list) \(names.count == 1 ? "is" : "are") still off for Fondation Computer Helper. Set up takes you there step by step."
        }
    }
}

/// Status glyph of a permission: green check, empty circle, amber warning, spinner.
struct RemoteDesktopSetupIcon: View {
    @Environment(\.colorScheme) private var scheme
    let state: HelperSetupState

    var body: some View {
        Group {
            switch state {
            case .granted:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(FStyle.done)
            case .missing:
                Image(systemName: "circle").foregroundStyle(SettingsColors.muted(scheme))
            case .stale:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(FondationPalette.amber)
            case .unknown:
                ProgressView().controlSize(.mini)
            }
        }
        .font(.system(size: 15))
        .frame(width: 18, height: 18)
        .accessibilityLabel(Self.label(state))
    }

    static func label(_ state: HelperSetupState) -> String {
        switch state {
        case .granted: "Allowed"
        case .missing: "Off"
        case .stale: "Needs a fix"
        case .unknown: "Checking"
        }
    }
}

// MARK: - Sheet

/// The guided sheet, bound to the shared controller.
struct RemoteDesktopSetupSheet: View {
    @Bindable var store: FondationStoreViewModel
    @State private var controller = RemoteDesktopSetupController.shared

    var body: some View {
        RemoteDesktopSetupSheetContent(
            setup: controller.setup, now: controller.now,
            relaunched: controller.relaunchedForScreenRecording, helperBundled: controller.helperBundled,
            onAsk: { controller.ask($0) }, onOpenSettings: { controller.openSettings($0) },
            onReveal: { controller.revealHelper() }, onRetry: { controller.retryHelper() },
            onClose: { controller.sheetShown = false })
        .onAppear { controller.appear(store) }
        .onDisappear { controller.disappear() }
    }
}

/// The sheet's drawing, from plain values (also rendered by the debug snapshots).
struct RemoteDesktopSetupSheetContent: View {
    @Environment(\.colorScheme) private var scheme
    let setup: HelperPermissionSetup
    let now: Date
    let relaunched: Bool
    let helperBundled: Bool
    let onAsk: (HelperSetupPermission) -> Void
    let onOpenSettings: (HelperSetupPermission) -> Void
    let onReveal: () -> Void
    let onRetry: () -> Void
    let onClose: () -> Void

    private var summary: HelperSetupSummary { setup.summary(now: now) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if summary == .ready {
                done
            } else {
                header
                steps
                footer
            }
        }
        .padding(22)
        .frame(width: 540)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Set up remote desktop").font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SettingsColors.strong(scheme))
            Text(subtitle)
                .font(SFont.ui(12.5)).foregroundStyle(SettingsColors.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        switch summary {
        case .helperOff:
            RemoteDesktopSetupRows.detail(summary, setup: setup, now: now, bundled: helperBundled)
        case .checking:
            "Starting Fondation Computer Helper to read its permissions."
        default:
            "\(summary.title). Fondation Computer Helper shows the screen and uses the pointer and keyboard for your iPhone and iPad. Each step ticks by itself."
        }
    }

    private var steps: some View {
        let current = setup.next(now: now)
        return VStack(spacing: 0) {
            ForEach(Array(HelperSetupPermission.allCases.enumerated()), id: \.element) { i, p in
                if i > 0 { Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1) }
                step(p, number: i + 1, current: p == current)
            }
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SettingsColors.card(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(SettingsColors.cardBorder(scheme), lineWidth: 1))
    }

    private func step(_ p: HelperSetupPermission, number: Int, current: Bool) -> some View {
        let state = setup.state(p, now: now)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                stepBadge(state, number: number, current: current)
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.title).font(SFont.ui(13.5, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                    Text(p.detail).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Text(RemoteDesktopSetupIcon.label(state))
                    .font(SFont.ui(12)).foregroundStyle(state == .granted ? FStyle.done : SettingsColors.muted(scheme))
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Step \(number), \(p.title), \(RemoteDesktopSetupIcon.label(state))")
            if current, state != .unknown {
                VStack(alignment: .leading, spacing: 10) {
                    if state == .stale {
                        staleNotice(p)
                    } else {
                        Text(Self.instruction(p, relaunched: relaunched))
                            .font(SFont.ui(12.5)).foregroundStyle(SettingsColors.strong(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        SButton(setup.askedAt[p] == nil ? "Allow \(p.title)" : "Open System Settings",
                                prominent: true) {
                            if setup.askedAt[p] == nil { onAsk(p) } else { onOpenSettings(p) }
                        }
                        .accessibilityHint("Shows the macOS prompt and opens Privacy & Security, \(p.title)")
                        Spacer(minLength: 0)
                    }
                    helperTile
                }
                .padding(.leading, 34)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(current && state != .granted ? Color.accentColor.opacity(0.06) : Color.clear)
    }

    static func instruction(_ p: HelperSetupPermission, relaunched: Bool) -> String {
        switch p {
        case .screenRecording:
            relaunched
                ? "Fondation restarted Fondation Computer Helper so Screen Recording applies. If it is still off, turn on Fondation Computer Helper in the list."
                : "Click Allow when macOS asks, or turn on Fondation Computer Helper in the list. If macOS offers to quit and reopen it, Fondation does it for you."
        case .accessibility:
            "Click Open System Settings when macOS asks, then turn on Fondation Computer Helper in the list. Touch ID or your password confirms it."
        }
    }

    private func staleNotice(_ p: HelperSetupPermission) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FondationPalette.amber)
                .accessibilityHidden(true)
            Text("Fondation Computer Helper still reports \(p.title) off. The entry in the list is likely from an older copy of Fondation. Turn Fondation Computer Helper off and on again, or remove it with − and add it back.")
                .font(SFont.ui(12.5)).foregroundStyle(SettingsColors.strong(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FondationPalette.amber.opacity(0.1)))
        .accessibilityElement(children: .combine)
    }

    /// The helper's icon, draggable into the list in System Settings, and "Show in Finder".
    @ViewBuilder private var helperTile: some View {
        if helperBundled, let url = ComputerHelperLauncher.bundledURL {
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable().frame(width: 30, height: 30)
                    .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
                    .help("Drag into the list in System Settings")
                    .accessibilityLabel("Fondation Computer Helper icon, drag it into the list in System Settings")
                Text("Not in the list? Drag this icon into it, or click + and choose it.")
                    .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                SSmallButton("Show in Finder", icon: "folder") { onReveal() }
                    .accessibilityLabel("Show Fondation Computer Helper in Finder")
            }
        } else {
            HStack(spacing: 10) {
                Image(systemName: "app.dashed").font(.system(size: 24)).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 30, height: 30).accessibilityHidden(true)
                Text("Not in the list? Drag Fondation Computer Helper into it from Finder, or click + and choose it.")
                    .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func stepBadge(_ state: HelperSetupState, number: Int, current: Bool) -> some View {
        ZStack {
            switch state {
            case .granted:
                Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(FStyle.done)
            case .stale:
                Image(systemName: "exclamationmark.circle.fill").font(.system(size: 20)).foregroundStyle(FondationPalette.amber)
            case .unknown:
                ProgressView().controlSize(.small)
            case .missing:
                Circle().strokeBorder(current ? Color.accentColor : SettingsColors.muted(scheme).opacity(0.6), lineWidth: 1.5)
                Text("\(number)").font(SFont.ui(11.5, .semibold))
                    .foregroundStyle(current ? Color.accentColor : SettingsColors.muted(scheme))
            }
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }

    private var footer: some View {
        HStack {
            Text("You can finish later from Settings > Remote desktop.")
                .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            Spacer()
            if summary == .helperOff, helperBundled {
                SButton("Try again") { onRetry() }
            }
            SButton("Close") { onClose() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private var done: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44)).foregroundStyle(FStyle.done)
                .accessibilityHidden(true)
            Text("Remote desktop is ready").font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SettingsColors.strong(scheme))
            Text("Your iPhone and iPad can show this Mac's screen and use its pointer and keyboard.")
                .font(SFont.ui(12.5)).foregroundStyle(SettingsColors.muted(scheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            SButton("Done", prominent: true) { onClose() }
                .keyboardShortcut(.defaultAction)
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
    }
}
