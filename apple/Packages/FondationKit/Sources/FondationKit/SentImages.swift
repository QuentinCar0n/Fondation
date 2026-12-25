import SwiftUI

// The images of a sent message (#25): their identity, their place in the column, and the pages of the
// full screen viewer.

/// An attachment at its place in the message: the same file can be there twice.
struct SentPiece: Identifiable {
    let asset: AssetRef
    let id: String

    static func all(_ assets: [AssetRef]) -> [SentPiece] {
        assets.enumerated().map { SentPiece(asset: $0.element, id: "\($0.offset):\($0.element.hashBlake3)") }
    }
}

/// The thumbnails of a message: as many on a line as the column takes, then the next line, each line on the
/// side of the message. A timeline measures a row once, off screen, with a width and no height: the height
/// comes from the width in that same pass.
struct SentImagesLayout: Layout {
    static let side: CGFloat = 64
    static let gap: CGFloat = 6
    var alignment: HorizontalAlignment = .trailing

    /// At least one. No width, or an endless one: all of them.
    static func perLine(_ count: Int, width: CGFloat?) -> Int {
        Int(min(CGFloat(count), max(1, ((width ?? .infinity) + gap) / (side + gap))))
    }

    static func size(_ count: Int, width: CGFloat?) -> CGSize {
        guard count > 0 else { return .zero }
        let line = perLine(count, width: width)
        return CGSize(width: length(line), height: length((count + line - 1) / line))
    }

    /// Where each thumbnail goes in `size(count, width:)`.
    func frames(_ count: Int, width: CGFloat?) -> [CGRect] {
        let line = Self.perLine(count, width: width), step = Self.side + Self.gap
        return (0..<count).map { i in
            // The last line is often shorter: it stays on the side of the message.
            let missing = line - min(line, count - i / line * line)
            let start = alignment == .leading ? 0 : CGFloat(missing) * step
            return CGRect(x: start + CGFloat(i % line) * step, y: CGFloat(i / line) * step, width: Self.side, height: Self.side)
        }
    }

    /// `n` thumbnails side by side.
    private static func length(_ n: Int) -> CGFloat { CGFloat(n) * (side + gap) - gap }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        Self.size(subviews.count, width: proposal.width)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (thumb, frame) in zip(subviews, frames(subviews.count, width: proposal.width)) {
            thumb.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }
}

/// One image of the full screen viewer.
struct SentPage {
    let id: String
    let name: String
    var source: MarkdownMediaSource

    /// Nothing waits here: an image that is not on this device yet loads in its own page, from the host.
    static func all(_ images: [SentPiece], file: (AssetRef) -> URL?, address: (AssetRef) -> URL?) -> [SentPage] {
        images.compactMap { piece in
            let source = file(piece.asset).map(MarkdownMediaSource.local) ?? address(piece.asset).map(MarkdownMediaSource.web)
            return source.map { SentPage(id: piece.id, name: piece.asset.filename, source: $0) }
        }
    }
}
