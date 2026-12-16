import CoreGraphics
import Foundation

/// Screen areas the bot never acts on: the helper's own windows (the banner). They are left
/// out of captures, so the bot cannot see them; a `click`, `scroll` or drag end inside one is
/// refused (`invalid_args`) instead of landing on the banner's buttons, and every capture
/// lists them as `reservedRects` (`[x, y, w, h]` in that image's pixels).
enum ReservedArea {
    /// Global top-left frames of the shown own windows, read now (`kCGWindowBounds`, the
    /// space of CGEvent points).
    static func currentFrames() -> [CGRect] {
        let ids = OwnWindows.shared.ids
        guard !ids.isEmpty else { return [] }
        return WindowList.windows(onScreenOnly: false)
            .filter { ids.contains($0.id) }
            .map(\.frame)
    }

    /// The refusal for a screen point inside one of `reserved`, naming that rectangle in the
    /// pixels of `geometry`'s image.
    static func refusal(at point: CGPoint, reserved: [CGRect], geometry: CaptureGeometry)
        -> HelperFailure?
    {
        guard let hit = reserved.first(where: { $0.contains(point) }) else { return nil }
        let r = imageRect(hit, geometry: geometry) ?? hit
        return HelperFailure(
            .invalidArgs,
            "the point is on the Fondation banner (\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))); the banner is not part of the screen you control"
        )
    }

    /// `reserved` clipped to the captured frame, in image pixels, rounded outwards.
    static func imageRects(reserved: [CGRect], geometry: CaptureGeometry) -> [CGRect] {
        reserved.compactMap { imageRect($0, geometry: geometry) }
    }

    static func imageRect(_ screen: CGRect, geometry: CaptureGeometry) -> CGRect? {
        let clipped = screen.intersection(geometry.frame)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return nil }
        let a = geometry.imagePoint(CGPoint(x: clipped.minX, y: clipped.minY))
        let b = geometry.imagePoint(CGPoint(x: clipped.maxX, y: clipped.maxY))
        let x0 = a.x.rounded(.down)
        let y0 = a.y.rounded(.down)
        return CGRect(x: x0, y: y0, width: b.x.rounded(.up) - x0, height: b.y.rounded(.up) - y0)
    }

    static func infoValue(_ rects: [CGRect]) -> JSONValue {
        .array(rects.map { r in
            .array([r.minX, r.minY, r.width, r.height].map { .int(Int64($0)) })
        })
    }
}
