import FondationKit
import SwiftUI

// Settings > Extensions (plan 2026-12-19, task 4.2): the built-in extensions of this Mac's
// daemon, each with its permissions and an on/off switch. Nothing else: no install, no
// uninstall, no store. E2E ids: `fd.settings.page.extensions`, `fd.extensions.row.<id>` (value
// `enabled` | `disabled`), `fd.extensions.toggle.<id>`, `fd.extensions.permissions.<id>`.

struct ExtensionsSettingsPage: View {
    @Bindable var store: FondationStoreViewModel
    @State private var catalog = ExtensionCatalog.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SSection("Extensions", info: "Built-in features you can turn off. Turning one off hides it on this Mac and on your iPhone and iPad.") {
                if !catalog.loaded {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); SMuted("Loading extensions…") }
                        .padding(.vertical, 12)
                        .padding(.horizontal, FMetrics.hPadding)
                } else if catalog.legacy || catalog.extensions.isEmpty {
                    SRow("No extensions", catalog.legacy ? "Update Fondation on this Mac to manage its extensions." : "")
                } else {
                    ForEach(catalog.extensions) { info in
                        ExtensionSettingsRow(row: ExtensionRowModel(info), catalog: catalog)
                    }
                }
            }
            if let error = catalog.lastError, catalog.loaded {
                SMuted(error).padding(.horizontal, FMetrics.hPadding)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.settings.page.extensions")
        .task {
            if catalog.api !== store { catalog.api = store }
            await catalog.reload()
        }
    }
}

private struct ExtensionSettingsRow: View {
    let row: ExtensionRowModel
    let catalog: ExtensionCatalog
    @Environment(\.colorScheme) private var scheme
    @State private var busy = false
    @State private var error: String?
    @State private var showPermissions = false

    private var info: ExtensionInfo { row.info }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: Self.symbol(info.id))
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(FStyle.accent(scheme))
                    .frame(width: 28, height: 28)
                    .background(FStyle.accent(scheme).opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        SRowTitle(text: info.name)
                        if !info.version.isEmpty { SMuted(info.version) }
                        if info.builtin { SBadge("Built in") }
                    }
                    // Says what the extension is: its name alone does not.
                    if !info.summary.isEmpty {
                        SText(text: info.summary, size: 13.5, lineHeight: 19).foregroundStyle(SettingsColors.muted(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let line = row.stateLine {
                        HStack(spacing: 8) {
                            Label(line, systemImage: "exclamationmark.triangle").font(.system(size: 12.5)).foregroundStyle(.orange)
                            // Restart = off then on (resets the circuit breaker).
                            SSmallButton("Restart") { Task { await restart() } }.disabled(busy)
                        }
                    }
                    if let reason = row.policyReason { SMuted(reason) }
                    if let error { SMuted(error) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                SSwitch(isOn: Binding(get: { info.enabled }, set: { v in Task { await set(v) } }), label: "\(info.name) enabled")
                    .disabled(busy || row.toggleDisabled)
                    .accessibilityIdentifier("fd.extensions.toggle.\(info.id)")
            }
            DisclosureGroup(isExpanded: $showPermissions) {
                VStack(alignment: .leading, spacing: 4) {
                    if row.permissionWords.isEmpty {
                        SMuted("No special permissions")
                    } else {
                        ForEach(row.permissionWords, id: \.self) { word in
                            Label(word, systemImage: "checkmark.shield").font(.system(size: 12.5)).foregroundStyle(SettingsColors.muted(scheme))
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.leading, 4)
            } label: {
                Text("Permissions").font(.system(size: 12.5)).foregroundStyle(SettingsColors.muted(scheme))
            }
            .padding(.leading, 40)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Permissions: \(row.permissionsSummary)")
            .accessibilityIdentifier("fd.extensions.permissions.\(info.id)")
        }
        .padding(.horizontal, FMetrics.hPadding)
        .padding(.vertical, FMetrics.rowVPadding)
        .accessibilityElement(children: .contain)
        // E2E: on macOS a container has no AXValue, so a hidden text carries the row's id and
        // state (as fd.thread.status in ShellViews.swift).
        .overlay(alignment: .topLeading) {
            Text(row.stateValue)
                .font(.system(size: 1))
                .foregroundStyle(.clear)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityIdentifier("fd.extensions.row.\(info.id)")
        }
    }

    static func symbol(_ id: String) -> String {
        switch id {
        case KnownExtension.jumpspace: "rectangle.on.rectangle"
        case KnownExtension.automations: "moon.stars"
        default: "puzzlepiece.extension"
        }
    }

    private func set(_ on: Bool) async {
        busy = true
        defer { busy = false }
        do {
            try await catalog.setEnabled(info.id, on)
            error = nil
        } catch ExtensionToggleError.policy {
            error = "Your organization manages this extension."
        } catch ExtensionToggleError.macOnly {
            error = "Change this from the Fondation app on this Mac."
        } catch {
            self.error = "Could not change \(info.name). Try again."
        }
    }

    private func restart() async {
        await set(false)
        await set(true)
    }
}
