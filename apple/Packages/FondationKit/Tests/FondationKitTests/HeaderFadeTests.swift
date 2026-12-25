#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import FondationKit

/// The page of an artifact fades under the round buttons of the viewer (#31).
@MainActor
struct HeaderFadeTests {
    /// A black line of the page: gone at the top, faint behind the buttons, whole below the fade.
    @Test func thePageFadesUnderTheButtons() throws {
        let view = Color.black.overlay(HeaderFade(ground: .white)).frame(width: 10, height: 56 + HeaderFade.tail)
        let renderer = ImageRenderer(content: view)
        let image = try #require(renderer.cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        func light(_ y: Int) throws -> CGFloat { try #require(bitmap.colorAt(x: 5, y: y)?.usingColorSpace(.genericGray)).whiteComponent }
        #expect(try light(1) > 0.95)
        #expect(try light(28) > 0.85)
        #expect(try light(90) < 0.1)
    }
}
#endif
