import FondationKit
import SwiftUI

/// Simple mode: what the current mode lets the agent do, and where to change it. Shown from the
/// composer's + panel (ComposerAttachMenu), where the permission mode now lives.
struct PermissionModeExplanation: View {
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
