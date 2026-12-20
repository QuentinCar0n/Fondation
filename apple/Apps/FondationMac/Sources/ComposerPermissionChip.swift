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
                .foregroundStyle(FStyle.fgMuted(scheme))
            Label(display.title, systemImage: display.systemImage)
                .font(.system(size: 14))
                .foregroundStyle(display.isWarning ? FTone.warning.color : FStyle.fg(scheme))
            Text(display.detail)
                .font(.system(size: 12))
                .foregroundStyle(FStyle.fgMuted(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Text(PermissionModeDisplay.simpleModeNote)
                .font(.system(size: 11))
                .foregroundStyle(FStyle.fgMuted(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 272, alignment: .leading)
        .fPopoverChrome()
        .accessibilityElement(children: .combine)
    }
}

/// The composer shows the open thread's own permission mode, not the last one picked elsewhere
/// (a Full access thread shows its tag beside +). The new-thread draft keeps the mode picked for it.
struct ComposerThreadModeSync: ViewModifier {
    let store: FondationStoreViewModel
    @Binding var selectedMode: String
    /// Mode picked for the draft, kept while an existing thread is open.
    @State private var draftMode: String?

    func body(content: Content) -> some View {
        content.onChange(of: store.selectedThread.map { $0.id + "|" + $0.runtimeMode }, initial: true) { old, new in
            if let t = store.selectedThread {
                if old == nil, old != new, draftMode == nil { draftMode = selectedMode }
                selectedMode = RuntimeModes.validated(t.runtimeMode)
            } else if new != old {
                selectedMode = draftMode ?? store.settings?.defaultRuntimeMode ?? "auto"
                draftMode = nil
            }
        }
    }
}
