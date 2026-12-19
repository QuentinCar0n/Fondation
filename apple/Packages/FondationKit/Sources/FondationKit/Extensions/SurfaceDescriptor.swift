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
    /// Name of the T3 (lucide) icon, `T3IconName.rawValue` on the Mac.
    public let t3Icon: String
    public let sfSymbol: String
    /// nil = core.
    public let extensionId: String?
    public let platforms: Set<UIPlatform>
    public let order: Int

    public init(id: String, title: String, shortcutLetter: String? = nil, t3Icon: String = "", sfSymbol: String,
                extensionId: String? = nil, platforms: Set<UIPlatform>, order: Int) {
        self.id = id
        self.title = title
        self.shortcutLetter = shortcutLetter
        self.t3Icon = t3Icon
        self.sfSymbol = sfSymbol
        self.extensionId = extensionId
        self.platforms = platforms
        self.order = order
    }

    public var description: String { id }

    // Identity is the id: two descriptors with the same key are the same surface.
    public static func == (a: SurfaceDescriptor, b: SurfaceDescriptor) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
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
