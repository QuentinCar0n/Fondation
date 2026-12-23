import FondationKit
import SwiftUI

// Screens of declarative (tier B) extensions on iPhone and iPad. The manifest is enough: an enabled
// extension gets one row per surface it lists for this device, and the row opens it on the Chats stack.

/// One row per surface, for the full chats list (iPhone) and the sidebar (iPad).
struct MobileExtensionSurfaceRows: View {
    var body: some View {
        ForEach(ContributionRegistry.shared.manifestSurfaces(.current, catalog: .shared)) { s in
            MobileChatsDestinationRow(icon: s.sfSymbol, title: s.title, identifier: "fd.chats.extension.\(s.id)") {
                MobileScreens.push(.extensionSurface(s))
            }
        }
    }
}

/// The surface itself, under the system navigation bar.
struct MobileExtensionSurfaceScreen: View {
    @Bindable var store: FondationStoreViewModel
    let surface: SurfaceDescriptor

    var body: some View {
        DeclarativeSurface(store: store, extensionId: surface.extensionId ?? "", contributionId: surface.id,
                           refreshSeconds: surface.refreshSeconds)
            .navigationTitle(surface.title)
            .navigationBarTitleDisplayMode(.inline)
    }
}
