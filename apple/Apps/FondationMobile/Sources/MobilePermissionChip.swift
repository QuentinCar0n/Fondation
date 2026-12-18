import FondationKit
import SwiftUI

/// Shield chip of the composer accessory row, left of the model (design review THR-3): the runtime
/// mode stays visible in every thread, Simple mode included. In Advanced mode the menu picks one of
/// the four modes; in Simple mode it explains the current one (the picker is advanced, PLAN 2.3).
/// The picked mode is stored and sent as is (`RuntimeModes.validated`, audit SEC3).
struct MobilePermissionChip: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var permission: String
    /// iPad shows the short title next to the shield; iPhone shows the shield only (narrow row).
    var showsTitle: Bool
    @UIModeSetting private var uiMode
    @State private var limits = MobileThreadAManagedLimits.shared

    private var display: PermissionModeDisplay { PermissionModeDisplay(permission) }
    private var tint: Color { display.isWarning ? FTone.warning.color : T3.fgMuted(scheme) }

    private var selection: Binding<String> {
        Binding(get: { RuntimeModes.validated(permission) }, set: { new in
            guard new != permission else { return }
            permission = RuntimeModes.validated(new)
            Haptics.select()
        })
    }

    var body: some View {
        Menu {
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
        } label: {
            HStack(spacing: 5) {
                Image(systemName: display.systemImage)
                    .font(.system(size: 14, weight: .medium))
                if showsTitle {
                    Text(display.chipTitle)
                        .font(.system(size: 14, weight: display.isWarning ? .medium : .regular))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, showsTitle ? 8 : 0)
            .frame(minWidth: showsTitle ? nil : 36, minHeight: 28)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .fixedSize()
        .accessibilityLabel(display.accessibilityLabel)
        .accessibilityHint(uiMode == .advanced ? "Changes what the agent may do without asking." : display.detail)
        .e2eMarker("fd.composer.mode", value: MobileE2E.modeValue(permission)) // E2E contract
    }
}
