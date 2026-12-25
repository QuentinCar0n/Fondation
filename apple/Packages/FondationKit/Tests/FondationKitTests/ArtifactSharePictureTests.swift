import CoreTransferable
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import FondationKit

/// What the share sheet reads for the place beside the title (#31): it was a white symbol on nothing.
@MainActor
struct ArtifactSharePictureTests {
    /// A page whose left half has the color `left`, white on the right.
    private func page(_ left: CGColor, width: Int = 36, height: Int = 28) -> CGImage {
        let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: width, height: height))
        c.setFillColor(left)
        c.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        return c.makeImage()!
    }

    private let blue = CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
    private let red = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)

    /// The file the sheet gets: its size, how many of its points are solid, and its color near the left edge.
    @available(macOS 15.2, iOS 18.2, *)
    private func sheet(_ image: Image) async throws -> (width: Int, height: Int, solid: Double, plain: Bool, left: [UInt8]) {
        let data = try await image.exported(as: .png)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let file = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let w = file.width, h = file.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes {
            let c = CGContext(data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            c?.draw(file, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let solid = stride(from: 3, to: bytes.count, by: 4).count { bytes[$0] > 250 }
        let at = (h / 2 * w + w / 8) * 4
        return (w, h, Double(solid) / Double(w * h), ArtifactStill.isPlain(file), Array(bytes[at..<at + 3]))
    }

    private func viewer(_ artifact: String, version: Int, opening: CGImage?) throws -> ArtifactViewerModel {
        let item = try JSONDecoder().decode(TurnItem.self, from: Data("""
        {"id":"i","thread_id":"t","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"html_visual",\
        "html":"<p>1</p>","artifact":{"id":"\(artifact)","kind":"chart","state":"ready","version":\(version),"version_count":\(version)}}}
        """.utf8))
        return ArtifactViewerModel(item, store: FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!), opening: opening)
    }

    private let look = ArtifactLook(dark: false, script: "", page: 0xFFFFFF)

    @available(macOS 15.2, iOS 18.2, *)
    @Test func theSheetGetsTheStartOfThePage() async throws {
        let got = try await sheet(ArtifactSharePicture.image(page: page(blue)))
        #expect(got.width == 28 && got.height == 28)
        #expect(got.solid == 1)
        #expect(!got.plain)
        #expect(got.left[2] > 200 && got.left[0] < 60)
    }

    @available(macOS 15.2, iOS 18.2, *)
    @Test func withoutAPageTheSheetGetsTheIconOfTheApp() async throws {
        for none in [nil, page(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))] {
            let got = try await sheet(ArtifactSharePicture.image(page: none))
            #expect(got.width >= 60)
            #expect(got.solid > 0.4)
            #expect(!got.plain)
        }
    }

    /// The picture of the card is the page on screen, until another version is.
    @Test func thePictureIsTheOneOfTheVersionOnScreen() throws {
        let model = try viewer("art_share_a", version: 2, opening: page(blue))
        #expect(model.picture(look) != nil)
        model.opening = nil // the live page is painted
        #expect(model.picture(look) != nil)
        model.browsing = true
        model.selected = 1
        #expect(model.picture(look) == nil)
        #expect(try viewer("art_share_b", version: 1, opening: nil).picture(look) == nil)
    }

    /// The thumbnail of the version comes first: it is the page as it is now.
    @available(macOS 15.2, iOS 18.2, *)
    @Test func theThumbnailOfTheVersionIsUsed() async throws {
        let model = try viewer("art_share_c", version: 1, opening: page(blue))
        ArtifactPictures.shared.keep(page(red), ArtifactPictureRequest.thumb("art_share_c", 1, "<p>1</p>", look).key)
        let got = try await sheet(ArtifactSharePicture.image(page: model.picture(look)))
        #expect(got.left[0] > 200 && got.left[2] < 60)
    }
}
