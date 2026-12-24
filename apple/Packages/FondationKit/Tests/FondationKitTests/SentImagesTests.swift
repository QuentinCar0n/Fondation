import Foundation
import SwiftUI
import Testing
@testable import FondationKit

/// The images of a sent message: their place, their file on this device, what a tap opens (issue #25).
struct SentImagesTests {
    private func image(_ data: Data = Data([1]), name: String = "photo.png", hash: String = UUID().uuidString) -> AssetRef {
        AssetRef(hashBlake3: hash, filename: name, mime: "image/png", sizeBytes: UInt64(data.count))
    }

    private func images(_ count: Int) -> [AssetRef] { (0..<count).map { image(name: "\($0).png") } }

    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sent-images-\(UUID().uuidString)", isDirectory: true)
    }

    // ── Place ──

    private let sizes: [(count: Int, width: CGFloat, size: CGSize)] = [
        (1, 320, CGSize(width: 64, height: 64)),
        (1, 402, CGSize(width: 64, height: 64)),
        (1, 700, CGSize(width: 64, height: 64)),
        (5, 320, CGSize(width: 274, height: 134)),
        (5, 402, CGSize(width: 344, height: 64)),
        (5, 700, CGSize(width: 344, height: 64)),
        (6, 320, CGSize(width: 274, height: 134)),
        (6, 402, CGSize(width: 344, height: 134)),
        (6, 700, CGSize(width: 414, height: 64)),
        (10, 320, CGSize(width: 274, height: 204)),
        (10, 402, CGSize(width: 344, height: 134)),
        (10, 700, CGSize(width: 694, height: 64)),
    ]

    @Test func theHeightComesFromTheWidth() {
        for s in sizes { #expect(SentImagesLayout.size(s.count, width: s.width) == s.size, "\(s.count) images in \(s.width)") }
        // No width, an endless one, and less than one image.
        #expect(SentImagesLayout.size(10, width: nil) == CGSize(width: 694, height: 64))
        #expect(SentImagesLayout.size(10, width: .infinity) == CGSize(width: 694, height: 64))
        #expect(SentImagesLayout.size(3, width: 0) == CGSize(width: 64, height: 204))
        #expect(SentImagesLayout.size(0, width: 320) == .zero)
    }

    @Test func everyLineEndsOnTheSideOfTheMessage() {
        for s in sizes {
            let frames = SentImagesLayout().frames(s.count, width: s.width)
            let lines = Dictionary(grouping: frames, by: \.minY).values
            #expect(lines.allSatisfy { $0.map(\.maxX).max() == s.size.width }, "\(s.count) images in \(s.width)")
            #expect(frames.allSatisfy { CGRect(origin: .zero, size: s.size).contains($0) })
            for (i, a) in frames.enumerated() { #expect(!frames.dropFirst(i + 1).contains { $0.intersects(a) }) }
        }
        // Files of a finished chat are on the left.
        let left = SentImagesLayout(alignment: .leading).frames(6, width: 402)
        #expect(left.last?.origin == CGPoint(x: 0, y: 70))
    }

    #if os(macOS)
    /// The real view, measured like a row of the timeline: out of a window, with a width and an endless height.
    @MainActor @Test func aMessageStaysInItsColumn() {
        for s in sizes {
            let files = TimelineMessageAttachments(attachments: images(s.count))
            let alone = NSHostingController(rootView: files).sizeThatFits(in: CGSize(width: s.width, height: 10_000))
            #expect(alone == s.size, "\(s.count) images in \(s.width)")
            let row = HStack {
                Spacer(minLength: 56)
                VStack(alignment: .trailing, spacing: 6) {
                    Text("What do you see here?")
                    files
                }
            }
            #expect(NSHostingController(rootView: row).sizeThatFits(in: CGSize(width: s.width, height: 10_000)).width <= s.width)
        }
    }
    #endif

    // ── File on this device ──

    @Test func onlyACompleteFileIsUsed() async {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = MarkdownMediaSourceTests.png(width: 8, height: 8), asset = image(data)
        #expect(AttachmentFiles.ready(asset, in: dir) == nil)
        _ = await AttachmentFiles.keep(data.prefix(20), as: asset, in: dir)
        #expect(AttachmentFiles.ready(asset, in: dir) == nil)
        let file = await AttachmentFiles.keep(data, as: asset, in: dir)
        #expect(file?.lastPathComponent == "photo.png")
        #expect(AttachmentFiles.ready(asset, in: dir) == file)
    }

    @Test func theSameBytesSentUnderAnotherNameAreHere() async throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = MarkdownMediaSourceTests.png(width: 8, height: 8), first = image(data, name: "IMG_1.png")
        let second = image(data, name: "trip/holiday.png", hash: first.hashBlake3)
        _ = await AttachmentFiles.keep(data, as: first, in: dir)
        let file = try #require(AttachmentFiles.ready(second, in: dir))
        #expect(file.lastPathComponent == "trip_holiday.png")
        #expect(try Data(contentsOf: file) == data)
    }

    /// Hash and name come from the host: the file stays in the folder.
    @Test func theFileNeverLeavesTheFolder() {
        let dir = folder()
        for asset in [image(name: ".."), image(name: "../../x"), image(hash: "../.."), image(name: "", hash: "")] {
            #expect(AttachmentFiles.place(asset, in: dir).standardizedFileURL.path.hasPrefix(dir.standardizedFileURL.path + "/"))
        }
    }

    @MainActor private final class Host { var asked = 0 }

    @MainActor @Test func theHostIsAskedOnlyForAMissingFile() async {
        let dir = folder(), host = Host(), sent = URL(fileURLWithPath: "/from-the-host.png")
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = MarkdownMediaSourceTests.png(width: 8, height: 8), asset = image(data)
        let loader: @MainActor (AssetRef) async -> URL? = { _ in
            host.asked += 1
            return sent
        }
        #expect(await AttachmentFiles.file(asset, in: dir, loader: loader) == sent)
        #expect(host.asked == 1)
        let file = await AttachmentFiles.keep(data, as: asset, in: dir)
        #expect(await AttachmentFiles.file(asset, in: dir, loader: loader) == file)
        #expect(host.asked == 1)
        #expect(await AttachmentFiles.file(image(), in: dir, loader: nil) == nil)
    }

    // ── First frame ──

    /// Ready before the message shows, and sharp in its square whatever its shape.
    @Test func aSentImageHasItsThumbnail() async throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (width, height) in [(1200, 900), (900, 1200), (3000, 300), (300, 3000)] {
            let data = MarkdownMediaSourceTests.png(width: width, height: height), asset = image(data)
            #expect(AttachmentThumbs.cached(asset) == nil)
            #expect(await AttachmentFiles.sent(asset, data, in: dir) == asset)
            #expect(AttachmentFiles.ready(asset, in: dir) != nil)
            let thumb = try #require(AttachmentThumbs.cached(asset)?.cgImage, "\(width) x \(height)")
            #expect(min(thumb.width, thumb.height) >= 192 && max(thumb.width, thumb.height) < max(width, height), "\(thumb.width) x \(thumb.height)")
        }
    }

    #if os(macOS)
    @Test func anSVGKeepsItsThumbnailOnTheMac() async throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24"><rect width="24" height="24" fill="red"/></svg>"#.utf8)
        let asset = AssetRef(hashBlake3: UUID().uuidString, filename: "logo.svg", mime: "image/svg+xml", sizeBytes: UInt64(data.count))
        _ = await AttachmentFiles.sent(asset, data, in: dir)
        let thumb = try #require(AttachmentThumbs.cached(asset))
        #expect(thumb.cgImage.width >= 192)
    }
    #endif

    // ── Viewer ──

    @Test func theSameImageTwiceHasTwoIdentities() {
        let twice = image()
        #expect(Set(SentPiece.all([twice, twice]).map(\.id)).count == 2)
    }

    /// Nothing is awaited: the pages that have no file yet read it from the host.
    @Test func aTapOpensEveryImageAtOnce() {
        let far = image(), here = image()
        let pieces = SentPiece.all([far, here, here]), file = URL(fileURLWithPath: "/photo.png")
        let pages = SentPage.all(pieces, file: { $0 == here ? file : nil }, address: { URL(string: "http://host/\($0.hashBlake3)") })
        #expect(pages.map(\.id) == pieces.map(\.id))
        #expect(pages.map(\.source) == [.web(URL(string: "http://host/\(far.hashBlake3)")!), .local(file), .local(file)])
        #expect(pages.map(\.name) == ["photo.png", "photo.png", "photo.png"])
        // Neither a file nor a host: no page, and the tap says so.
        #expect(SentPage.all(pieces, file: { _ in nil }, address: { _ in nil }).isEmpty)
    }
}
