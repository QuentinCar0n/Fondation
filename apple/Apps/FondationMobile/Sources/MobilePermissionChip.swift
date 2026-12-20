import FondationKit
import SwiftUI

/// Permission mode inside the composer's + menu (UI reference audit 2026-12-19, item 1): the resting
/// composer row shows only +, model, mic and send. In Advanced mode the submenu picks one of the four
/// modes; in Simple mode it explains the current one (the picker is advanced, PLAN 2.3).
/// The picked mode is stored and sent as is (`RuntimeModes.validated`, audit SEC3).
struct MobilePermissionMenuItems: View {
    @Binding var permission: String
    /// `true`: the choices themselves (inside a menu of their own); `false`: a "Permissions" submenu.
    var flat = false
    @UIModeSetting private var uiMode
    @State private var limits = MobileThreadAManagedLimits.shared

    private var display: PermissionModeDisplay { PermissionModeDisplay(permission) }

    private var selection: Binding<String> {
        Binding(get: { RuntimeModes.validated(permission) }, set: { new in
            guard new != permission else { return }
            permission = RuntimeModes.validated(new)
            Haptics.select()
        })
    }

    var body: some View {
        if flat {
            choices
        } else {
            Menu { choices } label: {
                Label {
                    Text("Permissions")
                    Text(display.title)
                } icon: {
                    Image(systemName: display.systemImage)
                }
            }
            .accessibilityLabel(display.accessibilityLabel)
            .accessibilityHint(uiMode == .advanced ? "Changes what the agent may do without asking." : display.detail)
        }
    }

    @ViewBuilder private var choices: some View {
        if uiMode == .advanced {
            Picker("Permissions", selection: selection) {
                ForEach(PermissionModeDisplay.all, id: \.mode) { d in
                    Label(d.title, systemImage: d.systemImage).tag(d.mode)
                        // Managed policy: a mode above the ceiling stays listed, disabled.
                        .disabled(limits.target(for: d.mode) != nil)
                }
            }
            Section { Text(display.detail) }
        } else {
            Section(display.title) {
                Text(display.detail)
                Text(PermissionModeDisplay.simpleModeNote)
            }
        }
    }
}

/// One quiet line above the composer's control row, shown only when the mode is not a safe default
/// (for example "Full access"), so a risky mode stays visible without a resting chip (THR-3).
/// A tap opens the same choices as the + menu.
struct MobilePermissionNote: View {
    @Binding var permission: String
    /// iPhone (home redesign, 2026-12-19): the glyph alone, inside the control row, instead of a line.
    var compact = false

    private var display: PermissionModeDisplay { PermissionModeDisplay(permission) }

    var body: some View {
        if display.isWarning && compact {
            Menu {
                MobilePermissionMenuItems(permission: $permission, flat: true)
            } label: {
                Image(systemName: display.systemImage)
                    .font(.scaled(13, weight: .semibold))
                    .foregroundStyle(MStyle.warning)
                    .frame(width: 28, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(display.accessibilityLabel)
            .accessibilityHint("Shows the permission choices")
            .accessibilityIdentifier("fd.composer.risk")
            .transition(.opacity)
        } else if display.isWarning {
            Menu {
                MobilePermissionMenuItems(permission: $permission, flat: true)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: display.systemImage).font(.scaled(12, weight: .medium))
                    Text(display.chipTitle).font(.scaled(13, weight: .medium)).lineLimit(1)
                }
                // MStyle.warning: darker amber in light mode (FTone.warning failed the contrast audit, E2E G3).
                .foregroundStyle(MStyle.warning)
                .padding(.horizontal, 12)
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(display.accessibilityLabel)
            .accessibilityHint("Shows the permission choices")
            .transition(.opacity)
        }
    }
}
