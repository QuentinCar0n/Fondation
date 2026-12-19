import FondationKit
import SwiftUI

/// A surface of the right panel (tab kind). Registry data (plan 2026-12-19, task 3.3): the core
/// surfaces are the static descriptors of FondationKit `CoreSurfaces.swift` (`.browser`,
/// `.diff`...), an enabled extension adds its own through `ContributionRegistry`. Keys and
/// letters are persisted (saved tabs, pop-out windows, ⌥⌘ shortcuts) and never change.
typealias RightSurface = SurfaceDescriptor

extension SurfaceDescriptor {
    /// The pop-out window value and the former enum's raw value: the title of a core surface
    /// ("Diff", "Pull request"...), the key of an extension surface.
    var rawValue: String { extensionId == nil ? title : id }

    /// Finds a surface by the value of a pop-out window (title of a core surface or key).
    @MainActor init?(rawValue: String) {
        let registry = ContributionRegistry.shared
        registry.registerMacCoreSurfaces()
        guard let s = registry.surfaces(.macos, catalog: .shared).first(where: { $0.rawValue == rawValue || $0.id == rawValue }) else { return nil }
        self = s
    }

    /// Every surface the panel can show now: the core ones and those of enabled extensions.
    @MainActor static var allCases: [RightSurface] {
        ContributionRegistry.shared.registerMacCoreSurfaces()
        return ContributionRegistry.shared.surfaces(.macos, catalog: .shared)
    }

    /// Short identifier (the persisted key).
    var key: String { id }

    /// Letter of the ⌥⌘ shortcut and of the "+" launcher key: the descriptor's, else the first
    /// letter of the key (an extension surface without its own letter).
    var shortcutKey: String { shortcutLetter ?? String(id.prefix(1)).uppercased() }

    var icon: String { sfSymbol }

    /// The view of an extension surface (core surfaces are drawn by the root view).
    @MainActor
    func extensionView(store: FondationStoreViewModel) -> some View {
        Group {
            if let v = ContributionRegistry.shared.view(surface: id, SurfaceContext(store: store, threadId: store.selectedThreadId)) {
                v
            } else if let ext = extensionId {
                // A tier B extension: its declarative UI, drawn natively.
                DeclarativeSurface(store: store, extensionId: ext, contributionId: id)
            }
        }
    }
}

extension T3Icon {
    /// A lucide icon by name (`SurfaceDescriptor.t3Icon`); an unknown name draws the zap icon.
    init(name: String, size: CGFloat = 16, color: Color? = nil) {
        self.init(name: T3IconName(rawValue: name) ?? .zap, size: size, color: color)
    }
}
