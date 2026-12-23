import SwiftUI

/// What a contributed view receives when the app builds it.
public struct SurfaceContext {
    public let store: FondationStoreViewModel?
    public let threadId: String?
    public init(store: FondationStoreViewModel?, threadId: String? = nil) {
        self.store = store
        self.threadId = threadId
    }
}

public struct SettingsContext {
    public let store: FondationStoreViewModel?
    public init(store: FondationStoreViewModel?) { self.store = store }
}

public struct PageContext {
    public let store: FondationStoreViewModel?
    public init(store: FondationStoreViewModel?) { self.store = store }
}

public struct LauncherContext {
    public let store: FondationStoreViewModel?
    public init(store: FondationStoreViewModel?) { self.store = store }
}

/// Builds the view of a declarative (tier B) `video_stream` node. Jumpspace sets it.
public protocol VideoStreamRenderer {
    @MainActor func makeView(url: URL) -> AnyView
}

/// Every UI piece the apps show beside the core: side panel surfaces, settings pages, main
/// pages and launchers. Core pieces register with `extensionId == nil` and always show; an
/// extension's pieces show only while `ExtensionCatalog.isEnabled` says so. A view builder is
/// optional: a core piece the app draws itself (a `switch` on the id) registers no view.
@MainActor
public final class ContributionRegistry {
    public static let shared = ContributionRegistry()

    struct Entry<D, C> {
        let descriptor: D
        let view: (@MainActor (C) -> AnyView)?
    }

    private(set) var surfaceEntries: [Entry<SurfaceDescriptor, SurfaceContext>] = []
    private(set) var settingsEntries: [Entry<SettingsPageDescriptor, SettingsContext>] = []
    private(set) var mainPageEntries: [Entry<MainPageDescriptor, PageContext>] = []
    private(set) var launcherEntries: [Entry<LauncherDescriptor, LauncherContext>] = []

    /// Renderer for `video_stream` nodes; nil shows a "Video unavailable" placeholder.
    public var videoRenderer: (any VideoStreamRenderer)?

    public init() {}

    /// Debug builds stop on a duplicate id; release keeps the first registration. Tests turn it off.
    var assertsOnDuplicate = true

    private func duplicate(_ kind: String, _ id: String) {
        if assertsOnDuplicate { assertionFailure("ContributionRegistry: duplicate \(kind) id \(id)") }
    }

    // MARK: Registration

    public func register(surface: SurfaceDescriptor, view: (@MainActor (SurfaceContext) -> AnyView)? = nil) {
        guard !surfaceEntries.contains(where: { $0.descriptor.id == surface.id }) else { return duplicate("surface", surface.id) }
        surfaceEntries.append(Entry(descriptor: surface, view: view))
    }

    public func register(settingsPage: SettingsPageDescriptor, view: (@MainActor (SettingsContext) -> AnyView)? = nil) {
        guard !settingsEntries.contains(where: { $0.descriptor.id == settingsPage.id }) else { return duplicate("settings page", settingsPage.id) }
        settingsEntries.append(Entry(descriptor: settingsPage, view: view))
    }

    public func register(mainPage: MainPageDescriptor, view: (@MainActor (PageContext) -> AnyView)? = nil) {
        guard !mainPageEntries.contains(where: { $0.descriptor.id == mainPage.id }) else { return duplicate("main page", mainPage.id) }
        mainPageEntries.append(Entry(descriptor: mainPage, view: view))
    }

    public func register(launcher: LauncherDescriptor, view: (@MainActor (LauncherContext) -> AnyView)? = nil) {
        guard !launcherEntries.contains(where: { $0.descriptor.id == launcher.id }) else { return duplicate("launcher", launcher.id) }
        launcherEntries.append(Entry(descriptor: launcher, view: view))
    }

    /// Registers only when the id is new (idempotent setup code called from several places).
    public func registerIfNeeded(surface: SurfaceDescriptor, view: (@MainActor (SurfaceContext) -> AnyView)? = nil) {
        if !surfaceEntries.contains(where: { $0.descriptor.id == surface.id }) { register(surface: surface, view: view) }
    }

    public func registerIfNeeded(settingsPage: SettingsPageDescriptor, view: (@MainActor (SettingsContext) -> AnyView)? = nil) {
        if !settingsEntries.contains(where: { $0.descriptor.id == settingsPage.id }) { register(settingsPage: settingsPage, view: view) }
    }

    public func registerIfNeeded(mainPage: MainPageDescriptor, view: (@MainActor (PageContext) -> AnyView)? = nil) {
        if !mainPageEntries.contains(where: { $0.descriptor.id == mainPage.id }) { register(mainPage: mainPage, view: view) }
    }

    public func registerIfNeeded(launcher: LauncherDescriptor, view: (@MainActor (LauncherContext) -> AnyView)? = nil) {
        if !launcherEntries.contains(where: { $0.descriptor.id == launcher.id }) { register(launcher: launcher, view: view) }
    }

    // MARK: Queries

    private static func visible(_ ext: String?, _ platforms: Set<UIPlatform>, _ p: UIPlatform, _ catalog: ExtensionCatalog?) -> Bool {
        guard platforms.contains(p) else { return false }
        guard let ext else { return true }
        return catalog?.isEnabled(ext) ?? LegacyExtensions.assumedPresent.contains(ext)
    }

    /// Core surfaces plus those of enabled extensions, for `p`, sorted by `order` (ties keep
    /// registration order). The surfaces of declarative extensions come last (`manifestSurfaces`).
    public func surfaces(_ p: UIPlatform, catalog: ExtensionCatalog?) -> [SurfaceDescriptor] {
        Self.sorted(surfaceEntries.map(\.descriptor).filter { Self.visible($0.extensionId, $0.platforms, p, catalog) }, \.order)
            + manifestSurfaces(p, catalog: catalog)
    }

    /// The surfaces that enabled declarative (tier B) extensions list in their manifest, in catalog
    /// order. Nothing registers them: they follow the catalog. An id the app already registered, or
    /// an earlier extension took, wins (ids are the keys of saved tabs).
    public func manifestSurfaces(_ p: UIPlatform, catalog: ExtensionCatalog?) -> [SurfaceDescriptor] {
        var taken = Set(surfaceEntries.map(\.descriptor.id))
        var out: [SurfaceDescriptor] = []
        for e in catalog?.extensions ?? [] where e.tier == "declarative" && catalog?.isEnabled(e.id) == true {
            for c in e.contributes.surface {
                let s = SurfaceDescriptor.fromManifest(e, c, order: 1000 + out.count)
                guard s.platforms.contains(p), taken.insert(s.id).inserted else { continue }
                out.append(s)
            }
        }
        return out
    }

    public func settingsPages(_ p: UIPlatform, catalog: ExtensionCatalog?) -> [SettingsPageDescriptor] {
        Self.sorted(settingsEntries.map(\.descriptor).filter { Self.visible($0.extensionId, $0.platforms, p, catalog) }, \.order)
    }

    public func mainPages(_ p: UIPlatform, catalog: ExtensionCatalog?) -> [MainPageDescriptor] {
        Self.sorted(mainPageEntries.map(\.descriptor).filter { Self.visible($0.extensionId, $0.platforms, p, catalog) }, \.order)
    }

    public func launchers(_ placement: LauncherPlacement, _ p: UIPlatform, catalog: ExtensionCatalog?) -> [LauncherDescriptor] {
        Self.sorted(launcherEntries.map(\.descriptor).filter { $0.placement == placement && Self.visible($0.extensionId, $0.platforms, p, catalog) }, \.order)
    }

    /// Every registered surface, whatever its state (lookups of persisted keys).
    public func surface(id: String) -> SurfaceDescriptor? { surfaceEntries.first { $0.descriptor.id == id }?.descriptor }
    public func settingsPage(id: String) -> SettingsPageDescriptor? { settingsEntries.first { $0.descriptor.id == id }?.descriptor }
    public func mainPage(id: String) -> MainPageDescriptor? { mainPageEntries.first { $0.descriptor.id == id }?.descriptor }
    public func launcher(id: String) -> LauncherDescriptor? { launcherEntries.first { $0.descriptor.id == id }?.descriptor }

    public func view(surface id: String, _ ctx: SurfaceContext) -> AnyView? { surfaceEntries.first { $0.descriptor.id == id }?.view?(ctx) }
    public func view(settingsPage id: String, _ ctx: SettingsContext) -> AnyView? { settingsEntries.first { $0.descriptor.id == id }?.view?(ctx) }
    public func view(mainPage id: String, _ ctx: PageContext) -> AnyView? { mainPageEntries.first { $0.descriptor.id == id }?.view?(ctx) }
    public func view(launcher id: String, _ ctx: LauncherContext) -> AnyView? { launcherEntries.first { $0.descriptor.id == id }?.view?(ctx) }

    private static func sorted<T>(_ list: [T], _ order: KeyPath<T, Int>) -> [T] {
        list.enumerated().sorted { a, b in
            a.element[keyPath: order] != b.element[keyPath: order] ? a.element[keyPath: order] < b.element[keyPath: order] : a.offset < b.offset
        }.map(\.element)
    }
}
