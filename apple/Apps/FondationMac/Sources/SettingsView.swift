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
