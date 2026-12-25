import SwiftUI
import Testing
@testable import FondationKit

@MainActor @Suite struct SettingsRowTests {
    /// The height of a row whose lines have these heights, on a page that gives it `offered`.
    private func height(_ lines: [CGFloat], offered: CGFloat?) throws -> CGFloat {
        let row = VStack(spacing: 2) { ForEach(lines.indices, id: \.self) { Color.black.frame(height: lines[$0]) } }
        let renderer = ImageRenderer(content: row.fRowHeight())
        renderer.proposedSize = ProposedViewSize(width: 300, height: offered)
        return CGFloat(try #require(renderer.cgImage).height)
    }

    /// Two lines at the usual text size, then at the largest one: whole, with the padding on both sides.
    @Test(arguments: [[20, 19], [31, 29]] as [[CGFloat]]) func twoLinesKeepTheirPadding(lines: [CGFloat]) throws {
        let whole = lines[0] + 2 + lines[1] + 2 * FMetrics.rowVPadding
        #expect(try height(lines, offered: nil) == whole)
        #expect(try height(lines, offered: FMetrics.rowMinHeight) == whole)
    }

    @Test func oneLineHasTheMinimumHeight() throws {
        #expect(try height([20], offered: nil) == max(FMetrics.rowMinHeight, 20 + 2 * FMetrics.rowVPadding))
    }

    /// The line between two rows of the Memory cards, on the greys measured under it: the glass of the
    /// Mac and of the iPhone in dark mode, then in light mode.
    @Test(arguments: [(60, ColorScheme.dark), (54, .dark), (39, .dark), (254, .light)]) func theLineShowsOnTheGlass(card: Int, scheme: ColorScheme) throws {
        let line = CentralMemoryDivider().frame(width: 40).background(Color(.sRGB, white: Double(card) / 255))
        let renderer = ImageRenderer(content: line.environment(\.displayScale, 1).environment(\.colorScheme, scheme))
        let image = try #require(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                             space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        // The line starts 14 pt after the edge of the card.
        let (under, drawn) = (luminance(pixels[4 * 4]), luminance(pixels[30 * 4]))
        #expect((max(under, drawn) + 0.05) / (min(under, drawn) + 0.05) >= 1.15)
    }

    private func luminance(_ value: UInt8) -> Double {
        let v = Double(value) / 255
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
}
