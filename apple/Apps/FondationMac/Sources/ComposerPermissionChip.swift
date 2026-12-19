import FondationKit
import SwiftUI

/// Shield chip of the composer row, left of the model (design review THR-3): the runtime mode is
/// always visible, in Simple mode too. A tap opens the Permissions panel in Advanced mode, and an
/// explanation in Simple mode (where the picker is an advanced control, PLAN 2.3). The picked
/// mode is sent as is (`PermissionMode.rawValue`, audit SEC3).
struct ComposerPermissionChip: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.composerCompact) private var compact
    @Binding var mode: PermissionMode
    @State private var open = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "permissions"
    @State private var hover = false
    @UIModeSetting private var uiMode

    private var display: PermissionModeDisplay { PermissionModeDisplay(mode.rawValue) }
    private var tint: Color { display.isWarning ? FTone.warning.color : T3.fgMuted(scheme) }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: display.systemImage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(tint)
                if !compact {
                    Text(display.chipTitle)
                        .font(.system(size: 12, weight: display.isWarning ? .medium : .regular))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, compact ? 0 : 8)
            .frame(minWidth: compact ? 28 : nil)
            .frame(height: 28)
            .background(open || hover ? T3.fg(scheme).opacity(0.06) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("\(display.title): \(display.detail)")
        .accessibilityLabel(display.accessibilityLabel)
        // E2E bench (scripts/e2e-user/CONTRACT.md): the raw runtime mode.
        .e2eMarker("fd.composer.mode", value: mode.rawValue)
        .t3Popover(isPresented: $open, id: "permissions", placement: .aboveTrailing) {
            if uiMode == .advanced {
                PermissionsPanel(mode: $mode) { open = false }
            } else {
                PermissionModeExplanation(display: display)
            }
        }
    }
}

/// Simple mode: what the current mode lets the agent do, and where to change it.
private struct PermissionModeExplanation: View {
    @Environment(\.colorScheme) private var scheme
    let display: PermissionModeDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Permissions")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(T3.fgMuted(scheme))
            Label(display.title, systemImage: display.systemImage)
                .font(.system(size: 14))
                .foregroundStyle(display.isWarning ? FTone.warning.color : T3.fg(scheme))
            Text(display.detail)
                .font(.system(size: 12))
                .foregroundStyle(T3.fgMuted(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Text(PermissionModeDisplay.simpleModeNote)
                .font(.system(size: 11))
                .foregroundStyle(T3.fgMuted(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 272, alignment: .leading)
        .t3PopoverChrome()
        .accessibilityElement(children: .combine)
    }
}
