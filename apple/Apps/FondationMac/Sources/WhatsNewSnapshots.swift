import AppKit
import FondationKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

#if DEBUG
/// FONDATION_RENDER_WHATS_NEW=<folder>: renders the What's New sheet of the bundled notes to PNG,
/// dark and light, then quits. Design check only: no daemon, nothing saved.
enum WhatsNewSnapshots {
    @MainActor static func runIfRequested() {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_WHATS_NEW"] else { return }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        guard let edition = ReleaseNotes.bundled.editions.first else { exit(1) }
        WhatsNewPictures.load(edition)
        for scheme in [ColorScheme.dark, .light] {
            let tag = scheme == .dark ? "dark" : "light"
            let sheet = MacWhatsNewSheet(edition: edition, onContinue: {}, still: true)
            // Whole sheet, then the part a 760 pt sheet shows before scrolling.
            write(sheet, scheme, out.appendingPathComponent("mac-whats-new-full-\(tag).png"))
            write(sheet.frame(height: 760, alignment: .top).clipped(), scheme, out.appendingPathComponent("mac-whats-new-\(tag).png"))
        }
        print("what's new snapshots written to \(out.path)")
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
