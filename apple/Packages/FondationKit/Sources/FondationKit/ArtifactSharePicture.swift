import SwiftUI

// The picture beside the title in the share sheet (#31). The sheet asks for a file of the picture: a
// symbol comes out as a white glyph on nothing, so the place looked empty.

@MainActor
enum ArtifactSharePicture {
    /// The page when a picture of it exists already (none is drawn for this), else the icon of the app.
    static func image(page: CGImage?) -> Image {
        if let page, !ArtifactStill.isPlain(page) { return Image(decorative: square(page), scale: 1) }
        if let icon = appIcon { return Image(decorative: icon, scale: 1) }
        return Image(systemName: "doc.richtext")
    }

    /// The place is a square: the start of the page, where its title is, not its middle.
    static func square(_ page: CGImage) -> CGImage {
        let side = min(page.width, page.height)
        return page.cropping(to: CGRect(x: 0, y: 0, width: side, height: side)) ?? page
    }

    private static let appIcon: CGImage? = {
        #if os(iOS)
        let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
        let files = (icons?["CFBundlePrimaryIcon"] as? [String: Any])?["CFBundleIconFiles"] as? [String]
        return files?.last.flatMap { UIImage(named: $0)?.cgImage }
        #else
        var box = CGRect(x: 0, y: 0, width: 128, height: 128)
        return NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath).cgImage(forProposedRect: &box, context: nil, hints: nil)
        #endif
    }()
}
