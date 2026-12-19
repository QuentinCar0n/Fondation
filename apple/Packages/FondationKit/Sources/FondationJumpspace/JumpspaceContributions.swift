import FondationKit
import SwiftUI

/// Jumpspace (remote control of the Mac from an iPhone or iPad) as a bundled extension
/// (plan 2026-12-19-extensions-phases-1-5, task 5.4). Its pieces show only while the daemon lists
/// `dev.fondation.jumpspace` as enabled, or on an older daemon without `/api/extensions`.
public enum Jumpspace {
    public static let extensionId = KnownExtension.jumpspace

    /// Side panel surface: the Mac screen (iPhone and iPad).
    public static let surface = SurfaceDescriptor(
        id: "remote-desktop", title: "Mac screen", sfSymbol: "display",
        extensionId: extensionId, platforms: [.ios, .ipados], order: 100)

    /// "Connect to <Mac>" in the chats header menu (iPhone).
    public static let headerLauncher = LauncherDescriptor(
        id: "remote-desktop-header", title: "Mac screen", symbol: "display", placement: .chatsHeader,
        extensionId: extensionId, platforms: [.ios, .ipados], order: 100)

    /// The Jumpspace row of Settings > Computers.
    public static let computersLauncher = LauncherDescriptor(
        id: "remote-desktop-computers", title: "Jumpspace", symbol: "display", placement: .computersRow,
        extensionId: extensionId, platforms: [.ios, .ipados], order: 100)

    /// Registers the store, the surface and the launchers. Idempotent: the apps call it at launch.
    /// The apps still draw these pieces themselves (a `switch` on the id); the registry decides
    /// whether they show.
    @MainActor
    public static func register(_ r: ContributionRegistry = .shared, stores: ExtensionStores = .shared) {
        stores.register(JumpspaceStore.shared)
        r.registerIfNeeded(surface: surface)
        r.registerIfNeeded(launcher: headerLauncher)
        r.registerIfNeeded(launcher: computersLauncher)
    }

    /// Whether the apps show Jumpspace for the connected daemon.
    @MainActor
    public static func isEnabled(_ catalog: ExtensionCatalog = .shared) -> Bool {
        catalog.isEnabled(extensionId)
    }
}
