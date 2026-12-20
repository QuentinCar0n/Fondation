import AppKit
import FondationKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Captures (Debug)

#if DEBUG
/// FONDATION_RENDER_WORDMARK_HERO=<folder>: renders the "What should we work on?" empty state and the
/// sidebar wordmark to PNG (dark and light), then quits. Design check only: no daemon, no account.
enum WordmarkHeroSnapshots {
    @MainActor static func runIfRequested() {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_WORDMARK_HERO"] else { return }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let theme = ProcessInfo.processInfo.environment["FONDATION_THEME"] ?? "fondation"
        for scheme in [ColorScheme.dark, .light] {
            let tag = "\(theme)-" + (scheme == .dark ? "dark" : "light")
            let hero = NoProjectsHero(onAdd: {}, onStartWithout: {}, still: true)
                .frame(width: 750, height: 720)
                .background(FStyle.canvas(scheme))
            write(hero, scheme, out.appendingPathComponent("mac-empty-state-\(tag).png"))
            let title = FondationWordmark(size: 14).padding(12).background(FStyle.canvas(scheme))
            write(title, scheme, out.appendingPathComponent("mac-sidebar-wordmark-\(tag).png"))
        }
        print("wordmark hero snapshots written to \(out.path)")
        exit(0)
    }

    @MainActor private static func write<V: View>(_ view: V, _ scheme: ColorScheme, _ url: URL) {
        let r = ImageRenderer(content: view.environment(\.colorScheme, scheme))
        r.scale = 2
        guard let img = r.cgImage, let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }
}
#endif
