import SwiftUI
import Testing
@testable import FondationKit

@MainActor @Suite struct HairlineHeightTests {
    /// How many separators of a list of five rows are in its picture.
    private func drawn(scale: CGFloat, _ line: some View) throws -> Int {
        let list = VStack(spacing: 0) {
            ForEach(0..<5, id: \.self) { i in
                Color.white.frame(height: 36)
                if i < 4 { line }
            }
        }
        .frame(width: 8).environment(\.displayScale, scale)
        let renderer = ImageRenderer(content: list)
        renderer.scale = scale
        let image = try #require(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height)
        let context = try #require(CGContext(data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let dark = (0..<image.height).map { pixels[$0 * image.width + image.width / 2] < 128 }
        return dark.indices.filter { dark[$0] && ($0 == 0 || !dark[$0 - 1]) }.count
    }

    @Test(arguments: [1, 2, 3] as [CGFloat]) func everySeparatorIsDrawn(scale: CGFloat) throws {
        #expect(try drawn(scale: scale, Rectangle().fill(.black).hairlineHeight()) == 4)
    }

    @Test func halfAPointExceptOnAScreenOfOnePixelPerPoint() {
        #expect([1, 2, 3].map { HairlineHeight.points(scale: $0) } == [1, 0.5, 0.5])
    }
}
