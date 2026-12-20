import FondationKit
import SwiftUI

// Remote desktop without the helper's permissions (owner review 2026-12-20): no dead end. The card
// names each permission still off and where the person at the Mac turns it on, "Show on Mac" opens
// the Mac's guided setup (`showDesktopSetupOnMac`, POST /api/desktop/setup/show: the Mac app comes
// to the front on Settings > Remote desktop), and the card keeps reading the Mac's status every
// 2 s: once both are on, the stream starts by itself. Close stays secondary. Remote desktop needs
// only Screen Recording and Accessibility (Input Monitoring is for bots).

struct DesktopPermissionsCard: View {
    let store: FondationStoreViewModel
    let onGranted: () -> Void
    let onClose: () -> Void

    @State private var permissions: DesktopPermissions?
    @State private var shown: ShowResult?
    @State private var asking = false

    enum ShowResult { case opened, failed }

    private var missing: [DesktopPermissionKind] {
        permissions?.missing ?? DesktopPermissionKind.allCases
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.shield").font(.system(size: 28)).foregroundStyle(.white.opacity(0.85))
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text("Turn on access on your Mac").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                Text(missing.count == 1 ? "Fondation Computer Helper needs one permission."
                                        : "Fondation Computer Helper needs two permissions.")
                    .font(.system(size: 14)).foregroundStyle(.white.opacity(0.75))
            }
            .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: 12) {
                ForEach(missing) { p in row(p) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            VStack(spacing: 10) {
                Button { Task { await showOnMac() } } label: {
                    Label(buttonTitle, systemImage: shown == .opened ? "checkmark" : "macbook")
                        .frame(maxWidth: .infinity)
                        .contentTransition(.opacity)
                }
                .fAccentProminentButton(glass: false)
                .disabled(asking || missing.isEmpty || shown == .opened)
                .accessibilityHint("Opens the setting on your Mac")
                .accessibilityIdentifier("fd.desktop.permissions.show")
                Button("Close") { onClose() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("fd.desktop.permissions.close")
            }
            if shown == .failed {
                Text("Open Fondation on your Mac, then Settings > Remote desktop.")
                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("fd.desktop.permissions.failed")
            }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(.white.opacity(0.7))
                Text(footnote).font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.leading)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("fd.desktop.permissions.waiting")
        }
        .padding(22)
        .frame(maxWidth: 380)
        .fondationGlass(RoundedRectangle(cornerRadius: 26, style: .continuous),
                        fallback: Color.black.opacity(0.55), border: .white.opacity(0.12))
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.desktop.permissions")
        .task { await watch() }
    }

    private var footnote: String { "Waiting for the Mac. The screen shows here once it's on." }

    private var buttonTitle: String {
        if asking { return "Opening…" }
        return shown == .opened ? "Opened on your Mac" : "Show on Mac"
    }

    private func row(_ p: DesktopPermissionKind) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: p == .screenRecording ? "rectangle.dashed.badge.record" : "hand.point.up.left")
                .font(.system(size: 17)).foregroundStyle(.white.opacity(0.85)).frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(p.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                Text(p.purpose).font(.system(size: 13)).foregroundStyle(.white.opacity(0.75))
                Text(p.settingsPath).font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fd.desktop.permissions.\(p.rawValue)")
    }

    private func showOnMac() async {
        guard !missing.isEmpty else { return }
        asking = true
        let ok = await store.showDesktopSetupOnMac()
        asking = false
        withAnimation(.easeOut(duration: 0.18)) { shown = ok ? .opened : .failed }
        guard ok else { return }
        // "Opened on your Mac" for a few seconds, then the button can ask again.
        try? await Task.sleep(for: .seconds(4))
        withAnimation(.easeOut(duration: 0.18)) { if shown == .opened { shown = nil } }
    }

    /// Reads the Mac's status every 2 s while the card shows; both on: the stream takes over.
    private func watch() async {
        while !Task.isCancelled {
            if let p = await currentPermissions() {
                permissions = p
                if p.allGranted { onGranted(); return }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func currentPermissions() async -> DesktopPermissions? {
        #if DEBUG
        if let fake = Self.testPermissions() { return fake }
        #endif
        return await store.desktopStatus()?.permissions
    }

    #if DEBUG
    /// `-FONDATION_TEST_DESKTOP_PERMISSIONS screen|both` (E2E): a Mac without them;
    /// `-FONDATION_TEST_DESKTOP_GRANT_AFTER_S <n>`: granted n seconds after the card first read them.
    static var testStart: Date?
    static func testPermissions() -> DesktopPermissions? {
        guard let v = UserDefaults.standard.string(forKey: "FONDATION_TEST_DESKTOP_PERMISSIONS") else { return nil }
        let start = testStart ?? Date()
        testStart = start
        if let s = Double(UserDefaults.standard.string(forKey: "FONDATION_TEST_DESKTOP_GRANT_AFTER_S") ?? ""),
           Date().timeIntervalSince(start) >= s {
            return DesktopPermissions(screenRecording: true, accessibility: true)
        }
        return DesktopPermissions(screenRecording: false, accessibility: v != "both")
    }
    #endif
}
