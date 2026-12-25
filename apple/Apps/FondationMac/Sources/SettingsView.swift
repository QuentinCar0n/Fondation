import AppKit
import FondationKit
import SwiftUI

/// Fenêtre Settings native (⌘,) : même contenu que l'overlay pour n'avoir qu'une source de vérité.
struct FondationSettingsView: View {
    @Bindable var store: FondationStoreViewModel

    var body: some View {
        SettingsRootView(store: store) { NSApp.keyWindow?.performClose(nil) }
            .frame(minWidth: 980, idealWidth: 1100, minHeight: 640, idealHeight: 760)
    }
}

/// Settings over the window. They fade in and out (they cut hard before the fluidity pass,
/// 2026-12-21); the fade is scoped here, so nothing under it (the timeline) animates with it.
struct SettingsOverlay: View {
    let store: FondationStoreViewModel
    @Binding var shown: Bool

    var body: some View {
        ZStack {
            if shown {
                ZStack {
                    Color.black.opacity(0.8).ignoresSafeArea()
                        .onTapGesture { shown = false }
                    GeometryReader { geo in
                        SettingsRootView(store: store) { shown = false }
                            .frame(width: max(0, min(1280, geo.size.width - 80)), height: max(0, min(960, geo.size.height - 120)))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .ignoresSafeArea()
                .transition(.opacity)
                .closesWithOneEscape { shown = false }
            }
        }
        .animation(FMotion.fade, value: shown)
    }
}
