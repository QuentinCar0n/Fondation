import FondationKit
import SwiftUI

// Settings > Extensions on iPhone and iPad (plan 2026-12-19, task 4.3): the connected Mac's
// built-in extensions, each with its permissions. The switch shows only when this phone may
// flip it: an extension with screen or input access can be turned off from here but only turned
// on from the Mac. Same e2e ids as the Mac page.

/// Whether Settings shows the Extensions entry: only for a daemon that lists its extensions.
enum MobileExtensionsEntry {
    @MainActor static func isShown(_ catalog: ExtensionCatalog) -> Bool { catalog.hasExtensionsPage }
}

struct MobileExtensionsPage: View {
    let store: FondationStoreViewModel
    @State private var catalog = ExtensionCatalog.shared

    var body: some View {
        MSPage {
            if !catalog.loaded {
                FEmptyState("Loading extensions", systemImage: "puzzlepiece.extension", working: true)
            } else if catalog.extensions.isEmpty {
                FEmptyState(catalog.legacy ? "Update Fondation on your Mac" : "No extensions yet",
                            systemImage: "puzzlepiece.extension",
                            message: catalog.legacy
                                ? "Its version is too old to manage extensions from this \(MobileConnectionPresence.deviceName)." : nil)
            } else {
                // One card per extension: its switch, then its permissions.
                ForEach(Array(catalog.extensions.enumerated()), id: \.element.id) { i, info in
                    MSSection(info: i == 0 ? "Turning an extension off hides it here and on the Mac." : nil) {
                        MobileExtensionRow(row: ExtensionRowModel(info), catalog: catalog)
                    }
                }
            }
            if let error = catalog.lastError, catalog.loaded { MSNote(error) }
        }
        .msPageChrome("Extensions")
        .accessibilityIdentifier("fd.settings.page.extensions")
        .task {
            if catalog.api !== store { catalog.api = store }
            await catalog.reload()
        }
        .refreshable { await catalog.reload() }
    }
}

struct MobileExtensionRow: View {
    let row: ExtensionRowModel
    let catalog: ExtensionCatalog
    @State private var busy = false
    @State private var error: String?
    @State private var showPermissions = false
    @Environment(\.msMetrics) private var m

    private var info: ExtensionInfo { row.info }

    /// The switch shows when the phone may change the current state.
    static func showsToggle(_ row: ExtensionRowModel) -> Bool { row.phoneCanToggle(on: !row.info.enabled) }

    @Environment(\.dynamicTypeSize) private var typeSize
    /// Accessibility text sizes: the switch goes under the words.
    private var large: Bool { typeSize.isAccessibilitySize }

    @ViewBuilder private var toggle: some View {
        if Self.showsToggle(row) {
            Toggle(info.name, isOn: Binding(get: { info.enabled }, set: { v in Task { await set(v) } }))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(MStyle.primary)
                .disabled(busy)
                .accessibilityLabel("\(info.name) enabled")
                .accessibilityIdentifier("fd.extensions.toggle.\(info.id)")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: large ? .top : .center, spacing: MSMetrics.rowIconGap) {
                Image(systemName: Self.symbol(info.id))
                    .glyphFont(17)
                    .foregroundStyle(MStyle.primary)
                    .frame(width: MSMetrics.rowIcon)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    TextStack(spacing: 6) {
                        Text(info.name).textFont(MSType.body)
                        if info.builtin {
                            Text("Built in").textFont(MSType.caption).foregroundStyle(MStyle.muted)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(MStyle.muted.opacity(0.12), in: Capsule())
                        }
                    }
                    // Says what the extension is: its name alone does not.
                    if !info.summary.isEmpty {
                        Text(info.summary).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                            .lineLimit(large ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let line = row.stateLine {
                        Text(line).textFont(MSType.footnote).foregroundStyle(MStyle.warning)
                    }
                    if !Self.showsToggle(row), let locked = row.phoneLockedText {
                        Text(locked).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    }
                    if let error { Text(error).textFont(MSType.footnote).foregroundStyle(MStyle.danger) }
                    if large { toggle }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !large { toggle }
            }
            .padding(.horizontal, m.hPad)
            .padding(.vertical, m.vPad)
            .frame(minHeight: MSMetrics.iconRow)
            MSSeparator(icon: true)
            permissions
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.extensions.row.\(info.id)")
        .accessibilityValue(row.stateValue)
    }

    /// A row that opens in place on what the extension may do, aligned with the extension's name.
    /// Muted: the extension is the one main item of the card.
    private var permissions: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(MobileMotion.snappy) { showPermissions.toggle() } } label: {
                HStack(spacing: MSMetrics.rowIconGap) {
                    Text("Permissions").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    MSChevron().rotationEffect(.degrees(showPermissions ? 90 : 0))
                }
                .padding(.leading, m.rowIconTextInset).padding(.trailing, m.hPad)
                .frame(minHeight: m.minRow)
                .contentShape(Rectangle())
            }
            .buttonStyle(MSPressStyle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Permissions: \(row.permissionsSummary)")
            .accessibilityValue(showPermissions ? "Expanded" : "Collapsed")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("fd.extensions.permissions.\(info.id)")
            if showPermissions {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(row.permissionWords.isEmpty ? ["No special permissions"] : row.permissionWords, id: \.self) { word in
                        Label(word, systemImage: "checkmark.shield").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, m.rowIconTextInset).padding(.trailing, m.hPad).padding(.bottom, m.vPad)
            }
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
        } catch ExtensionToggleError.macOnly {
            error = "Turn this on from the Mac."
        } catch ExtensionToggleError.policy {
            error = "Your organization manages this extension."
        } catch {
            self.error = "Could not change \(info.name). Try again."
        }
    }
}
