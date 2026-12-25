import Foundation

/// The platforms a contribution shows on.
public enum UIPlatform: String, Sendable, CaseIterable, Hashable {
    case macos, ios, ipados

    /// The platform this process runs on (iPad apps report `ipados`).
    @MainActor public static var current: UIPlatform {
        #if os(macOS)
        return .macos
        #else
        return ProcessInfo.processInfo.isiOSAppOnMac ? .macos : (isPad ? .ipados : .ios)
        #endif
    }

    #if os(iOS)
    @MainActor private static var isPad: Bool { UIDeviceIdiom.isPad }
    #endif
}

#if os(iOS)
import UIKit
@MainActor enum UIDeviceIdiom {
    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
}
#endif

/// A tab kind of a side panel (Mac right panel, iOS panel list). `id` is persisted (saved panel
/// tabs, shortcuts): never change it for an existing surface.
public struct SurfaceDescriptor: Hashable, Identifiable, Sendable, CustomStringConvertible {
    /// Persisted key ("browser", "mdevice"...).
    public let id: String
    public let title: String
    /// Letter of the ⌥⌘ shortcut and of the "+" launcher key (Mac).
    public let shortcutLetter: String?
    /// Name of the (lucide) icon, `FIconName.rawValue` on the Mac.
    public let fIcon: String
    public let sfSymbol: String
    /// nil = core.
    public let extensionId: String?
    public let platforms: Set<UIPlatform>
    public let order: Int
    /// Seconds between two renders of a declarative surface while it is visible; nil = once.
    public let refreshSeconds: Int?

    public init(id: String, title: String, shortcutLetter: String? = nil, fIcon: String = "", sfSymbol: String,
                extensionId: String? = nil, platforms: Set<UIPlatform>, order: Int, refreshSeconds: Int? = nil) {
        self.id = id
        self.title = title
        self.shortcutLetter = shortcutLetter
        self.fIcon = fIcon
        self.sfSymbol = sfSymbol
        self.extensionId = extensionId
        self.platforms = platforms
        self.order = order
        self.refreshSeconds = refreshSeconds
    }

    public var description: String { id }

    // Identity is the id: two descriptors with the same key are the same surface.
    public static func == (a: SurfaceDescriptor, b: SurfaceDescriptor) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

/// Icons an extension may name in its manifest. A name the app does not know draws the generic one.
public enum ExtensionIcon {
    public static let generic = "puzzlepiece.extension"
    private static let symbols = [
        "gauge": "gauge.with.dots.needle.50percent", "chart": "chart.xyaxis.line", "bell": "bell",
        "calendar": "calendar", "cloud": "cloud", "database": "cylinder.split.1x2", "globe": "globe",
        "terminal": "terminal", "tray": "tray", "wrench": "wrench.and.screwdriver",
    ]
    public static func symbol(_ name: String?) -> String { name.flatMap { symbols[$0] } ?? generic }
}

extension SurfaceDescriptor {
    /// The surface a declarative (tier B) extension lists in its manifest. No platform = all.
    static func fromManifest(_ e: ExtensionInfo, _ c: ExtensionContribution, order: Int) -> SurfaceDescriptor {
        let listed = Set(c.platforms.compactMap(UIPlatform.init(rawValue:)))
        return SurfaceDescriptor(id: c.id, title: c.title, fIcon: c.icon ?? "", sfSymbol: ExtensionIcon.symbol(c.icon),
                                 extensionId: e.id, platforms: c.platforms.isEmpty ? Set(UIPlatform.allCases) : listed,
                                 order: order, refreshSeconds: c.refreshSeconds)
    }
}

/// A Settings page (Mac sidebar, iOS settings list).
public struct SettingsPageDescriptor: Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    /// Title shown in the navigation bar; nil = `title`.
    public let navTitle: String?
    public let symbol: String
    /// Id of the sidebar destination that holds the page.
    public let destination: String
    public let advancedOnly: Bool
    public let extensionId: String?
    public let keywords: [String]
    public let platforms: Set<UIPlatform>
    public let order: Int

    public init(id: String, title: String, navTitle: String? = nil, symbol: String, destination: String,
                advancedOnly: Bool = false, extensionId: String? = nil, keywords: [String] = [],
                platforms: Set<UIPlatform> = [.macos], order: Int) {
        self.id = id
        self.title = title
        self.navTitle = navTitle
        self.symbol = symbol
        self.destination = destination
        self.advancedOnly = advancedOnly
        self.extensionId = extensionId
        self.keywords = keywords
        self.platforms = platforms
        self.order = order
    }

    public static func == (a: SettingsPageDescriptor, b: SettingsPageDescriptor) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

/// A full page of the main area (Mac sidebar page, iOS page).
public struct MainPageDescriptor: Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let symbol: String
    public let extensionId: String?
    public let platforms: Set<UIPlatform>
    public let order: Int

    public init(id: String, title: String, symbol: String, extensionId: String? = nil, platforms: Set<UIPlatform>, order: Int) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.extensionId = extensionId
        self.platforms = platforms
        self.order = order
    }

    public static func == (a: MainPageDescriptor, b: MainPageDescriptor) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

/// Where a launcher (a button that opens an extension's UI) sits.
public enum LauncherPlacement: String, Sendable, CaseIterable {
    case chatsHeader, chatsList, computersRow, macMenuBar
}

/// A button contributed to a fixed place of the apps.
public struct LauncherDescriptor: Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let symbol: String
    public let placement: LauncherPlacement
    public let extensionId: String?
    public let platforms: Set<UIPlatform>
    public let order: Int

    public init(id: String, title: String, symbol: String, placement: LauncherPlacement, extensionId: String? = nil,
                platforms: Set<UIPlatform>, order: Int = 0) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.placement = placement
        self.extensionId = extensionId
        self.platforms = platforms
        self.order = order
    }

    public static func == (a: LauncherDescriptor, b: LauncherDescriptor) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}
