import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FondationKit

/// Saving and sharing the files of a card (#29).
@MainActor
struct MediaExportTests {
    private func file(_ kind: MediaFile.Kind, _ hash: String, _ name: String = "a.png") -> MediaFile {
        MediaFile(kind: kind, place: .daemon(MediaFileRef(baseURL: URL(string: "http://h")!, hash: hash, filename: name, mime: "image/png", size: 1)), filename: name)
    }

    @Test func theMenuSaysWhatItSaves() {
        #expect(MediaExport.noun([file(.image, "a")]) == "image")
        #expect(MediaExport.noun([file(.image, "a"), file(.image, "b"), file(.image, "c")]) == "3 images")
        #expect(MediaExport.noun([file(.video, "a")]) == "video")
        #expect(MediaExport.noun([file(.audio, "a")]) == "audio")
        #expect(MediaExport.failureTitle(.save, [file(.image, "a"), file(.image, "b")]) == "Could not save 2 images")
        #expect(MediaExport.failureTitle(.share, [file(.video, "a")]) == "Could not share video")
    }

    @Test func filesSavedTogetherNeverTakeTheSameName() {
        let files = ["a/draft.png", "b/draft.png", "c/draft.png", "d/note", "e/note"].map { URL(filePath: "/tmp/\($0)") }
        let folder = URL(filePath: "/Users/me/Desktop")
        let names = MediaExport.names(files, in: folder) { $0.lastPathComponent == "draft 2.png" }
        #expect(names.map(\.lastPathComponent) == ["draft.png", "draft 3.png", "draft 4.png", "note", "note 2"])
        #expect(names.allSatisfy { $0.deletingLastPathComponent().path == folder.path })
    }

    @Test func aCopyLeavesTheFileOfTheCacheAlone() async throws {
        let bench = MediaBench()
        let ref = bench.file("aa", Data([1, 2, 3]), name: "First.png", mime: "image/png")
        let progress = Parts()
        let urls = try await MediaExport.fetch([MediaFile(kind: .image, place: .daemon(ref), filename: "First.png")], cache: bench.cache) { progress.all.append($0) }
        let copy = try MediaExport.copy(urls[0])
        #expect(copy != urls[0] && copy.lastPathComponent == "First.png")
        try Data([9]).write(to: copy)
        #expect(try Data(contentsOf: urls[0]) == Data([1, 2, 3]))
        for _ in 0..<40 where progress.all.last != 1 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(progress.all.last == 1)
    }

    #if os(macOS)
    @Test func aSavedFileHasTheBytesThatWereSent() async throws {
        let bench = MediaBench()
        let sent = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }), short = Data([4, 5, 6])
        let files = [bench.file("c1", sent, name: "film.mp4", mime: "video/mp4"), bench.file("c2", short, name: "note.m4a", mime: "audio/mp4")]
        let urls = try await MediaExport.fetch([MediaFile(kind: .video, place: .daemon(files[0]), filename: "film.mp4"),
                                                MediaFile(kind: .audio, place: .daemon(files[1]), filename: "note.m4a")], cache: bench.cache) { _ in }
        let folder = FileManager.default.temporaryDirectory.appending(path: "saved-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A new file, and one that the person chose to replace.
        let places = [folder.appending(path: "My film.mp4"), folder.appending(path: "old.m4a")]
        try Data(repeating: 9, count: 50).write(to: places[1])
        try MediaExport.write(urls, to: places)
        #expect(try Data(contentsOf: places[0]) == sent)
        #expect(try Data(contentsOf: places[1]) == short)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
        #expect(try Data(contentsOf: urls[1]) == short, "the cache keeps its own")
    }
    #endif

    @Test func severalFilesCountAsOneProgress() async throws {
        let bench = MediaBench()
        let files = (0..<4).map { MediaFile(kind: .image, place: .daemon(bench.file("b\($0)", Data(repeating: UInt8($0), count: 10), name: "\($0).png", mime: "image/png")), filename: "\($0).png") }
        let progress = Parts()
        #expect(try await MediaExport.fetch(files, cache: bench.cache) { progress.all.append($0) }.count == 4)
        for _ in 0..<40 where progress.all.last != 1 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(progress.all.last == 1 && progress.all.contains(0.25) && progress.all == progress.all.sorted())
    }

    /// The system reads the type of a file from its name: a picture of the web often has none.
    @Test func aCitedPictureHasAnExtension() throws {
        let bytes = NSMutableData()
        let to = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        let dot = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        CGImageDestinationAddImage(to, dot, nil)
        #expect(CGImageDestinationFinalize(to))
        let jpeg = bytes as Data
        #expect(MediaExport.name("draft.PNG", for: jpeg) == "draft.PNG")
        #expect(MediaExport.name("4f2a91", for: jpeg) == "4f2a91.jpeg")
        #expect(MediaExport.name("v1.2", for: jpeg) == "v1.2.jpeg")
        #expect(MediaExport.name("image", for: Data([1, 2])) == "image.png")
        // The path of a `data:` address is the picture itself.
        #expect(MarkdownMediaSource.web(URL(string: "data:image/png;base64,iVBORw0KGgo/abc")!).fileName == "image")
        #expect(MarkdownMediaSource.web(URL(string: "https://example.com/a/b.webp?w=3")!).fileName == "b.webp")
    }

    @MainActor private final class Parts { var all: [Double] = [] }
}
