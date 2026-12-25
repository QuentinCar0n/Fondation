import CoreGraphics
import Foundation
import Testing
@testable import FondationKit

/// The files, the sizes and the words of the media cards (#29).
struct MediaModelsTests {
    private let base = URL(string: "http://127.0.0.1:47800")!

    private func files(_ json: String) throws -> [MediaFile] {
        try JSONDecoder().decode([MediaFileDTO].self, from: Data(json.utf8)).compactMap { MediaFile($0, base: base) }
    }

    @Test func anItemOfTheDaemonBecomesFiles() throws {
        let f = try files("""
        [{"media_type":"video","hash_blake3":"77ab","filename":"first-hike.mp4","mime":"video/mp4","size_bytes":18350080,
          "width":1080,"height":1920,"duration_ms":42000,"poster":{"hash_blake3":"c01d","filename":"poster.jpg","mime":"image/jpeg","size_bytes":88211}},
         {"media_type":"hologram","hash_blake3":"1","filename":"x","mime":"x/y","size_bytes":1}]
        """)
        let video = try #require(f.first)
        #expect(f.count == 1) // an unknown type shows nothing
        #expect(video.id == "77ab" && video.kind == .video && video.seconds == 42 && video.aspect == 0.5625)
        #expect(video.title == "first-hike")
        #expect(video.spoken == "first-hike.mp4")
        #expect(video.poster?.url.absoluteString == "http://127.0.0.1:47800/api/media/files/c01d/file.jpg")
        guard case .daemon(let ref) = video.place else { Issue.record("not a daemon file"); return }
        #expect(ref.size == 18_350_080)
    }

    @Test func theCaptionIsTheTitleAndAltIsWhatVoiceOverSays() throws {
        let f = try files("""
        [{"media_type":"image","hash_blake3":"a","filename":"home.png","mime":"image/png","size_bytes":1,"width":1206,"height":2622,
          "alt":"The home screen in dark mode","caption":"Draft A"}]
        """)[0]
        #expect(f.title == "Draft A" && f.spoken == "The home screen in dark mode")
    }

    @Test func imagesShareACardAndTheRestStandsAlone() {
        func f(_ kind: MediaFile.Kind, _ n: Int) -> MediaFile { MediaFile(kind: kind, place: .url(URL(string: "http://h/\(n)")!), filename: "\(n)") }
        let all = [f(.image, 1), f(.image, 2), f(.video, 3), f(.audio, 4), f(.image, 5)]
        #expect(MediaFile.cards(all).map { $0.map(\.filename) } == [["1", "2"], ["3"], ["4"], ["5"]])
        #expect(MediaFile.cards([]).isEmpty)
    }

    @Test func aSoundOrAVideoCitedInAMessageGetsACard() throws {
        let video = try #require(MediaFile.cited(.host(path: "~/demo/first hike.MP4"), name: "The demo"))
        #expect(video.kind == .video && video.title == "The demo" && video.filename == "first hike.MP4" && video.seconds == 0)
        // Only the host knows this folder: the path stays as the message cites it.
        #expect(video.isElsewhere && video.address?.text == "~/demo/first hike.MP4" && video.address?.isPath == true)
        let sound = try #require(MediaFile.cited(.web(URL(string: "https://example.com/a/standup.m4a?x=1")!), name: ""))
        #expect(sound.kind == .audio && sound.title == "standup" && !sound.isElsewhere)
        #expect(sound.address?.text == "https://example.com/a/standup.m4a?x=1" && sound.address?.isPath == false)
        let here = try #require(MediaFile.cited(.local(URL(filePath: "/tmp/note.wav")), name: ""))
        #expect(!here.isElsewhere && here.address?.text == "/tmp/note.wav")
        #expect(MediaFile.cited(.local(URL(filePath: "/tmp/report.pdf")), name: "Report") == nil)
        #expect(MediaFile.cited(.host(path: "a.png"), name: "") == nil)
    }

    @Test func whereNoCardIsDrawnTheFilesAreOneLine() throws {
        func line(_ json: String) throws -> String? { try JSONDecoder().decode(TurnItemKindDTO.self, from: Data(json.utf8)).mediaLine }
        let image = #"{"media_type":"image","hash_blake3":"a","filename":"home.png","mime":"image/png","size_bytes":1,"alt":"The home screen"}"#
        let sound = #"{"media_type":"audio","hash_blake3":"b","filename":"note.m4a","mime":"audio/mp4","size_bytes":1}"#
        #expect(try line(#"{"type":"media","media":[\#(image)]}"#) == "Image: The home screen")
        #expect(try line(#"{"type":"media","caption":"Drafts","media":[\#(image),\#(image)]}"#) == "2 images: Drafts")
        #expect(try line(#"{"type":"media","caption":"","media":[\#(image),\#(image),\#(image)]}"#) == "3 images")
        #expect(try line(#"{"type":"media","media":[\#(sound)]}"#) == "Audio: note.m4a")
        #expect(try line(#"{"type":"media","media":[]}"#) == nil)
        #expect(try line(#"{"type":"assistant_message","text":"Hello"}"#) == nil)
    }

    @Test func times() {
        #expect(MediaTime.text(0) == "0:00" && MediaTime.text(42.9) == "0:42" && MediaTime.text(725) == "12:05" && MediaTime.text(3_723) == "1:02:03")
        #expect(MediaTime.text(.nan) == "0:00" && MediaTime.text(-3) == "0:00")
        #expect(MediaTime.detail(at: 0, of: 92) == "1:32")
        #expect(MediaTime.detail(at: 31.4, of: 92) == "0:31 of 1:32")
        #expect(MediaTime.detail(at: 95, of: 92) == "1:32 of 1:32")
        #expect(MediaTime.detail(at: 0, of: 0) == nil)
        #expect(MediaTime.detail(at: 5, of: 0) == "0:05")
    }

    // MARK: Sizes

    @Test func onePictureIsWholeAndNeverLargerThanItsPixels() {
        let wide = MediaLayout.single(aspect: 16 / 9, pixels: 1_920, width: 361)
        #expect(wide.size.width == 361 && abs(wide.height - 203) < 1)
        // A phone screen: as tall as allowed, with room on both sides.
        let tall = MediaLayout.single(aspect: 1_206 / 2_622, pixels: 1_206, width: 361)
        #expect(tall.height == (361 * 1.1).rounded() && tall.size.width < 361)
        #expect(abs(tall.size.width / tall.size.height - 1_206 / 2_622) < 0.001)
        let icon = MediaLayout.single(aspect: 1, pixels: 48, width: 361)
        #expect(icon.size == CGSize(width: 48, height: 48) && icon.height == MediaLayout.minHeight)
        #expect(MediaLayout.single(aspect: 0.0001, pixels: 10, width: 361).height <= 420)
        #expect(MediaLayout.single(aspect: 16 / 9, width: 1_000).height == MediaLayout.maxHeight)
    }

    @Test(arguments: [280, 361, 402, 720, 1_100] as [CGFloat], [
        [1.78, 1.78], [0.46, 0.46], [0.46, 1.78], [1.78, 1.78, 1.78], [0.46, 0.46, 0.46], [0.46, 1, 2],
        [0.46, 0.46, 0.46, 0.46], [1, 1, 1, 1], [1.5, 1, 1, 1, 1, 1, 1], [0.01, 30], [0.5, 0.75, 0.5],
    ] as [[CGFloat]])
    func pictureTogetherStayInsideTheCardAndApart(_ width: CGFloat, _ aspects: [CGFloat]) {
        let (height, tiles) = MediaLayout.group(aspects, width: width)
        #expect(tiles.count == min(aspects.count, 4))
        #expect(height > 60 && height <= 420)
        let card = CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: -0.01, dy: -0.01)
        for (i, a) in tiles.enumerated() {
            #expect(card.contains(a), "\(a) in \(card)")
            #expect(a.width > 1 && a.height > 40)
            for b in tiles[(i + 1)...] {
                // Never one over the other, and at least the gap between them.
                #expect(!a.insetBy(dx: -(MediaLayout.gap / 2 - 0.01), dy: -(MediaLayout.gap / 2 - 0.01)).intersects(b.insetBy(dx: -(MediaLayout.gap / 2 - 0.01), dy: -(MediaLayout.gap / 2 - 0.01))))
            }
        }
    }

    @Test func phoneScreensSideBySideAreWhole() {
        for n in 2...4 {
            let (_, tiles) = MediaLayout.group(Array(repeating: 0.46, count: n), width: 361)
            for t in tiles { #expect(abs(t.width / t.height - 0.46) < 0.001) }
        }
        // The mockup: one large and two small ones.
        let three = MediaLayout.group([1.5, 1, 1], width: 361).tiles
        #expect(abs(three[0].width - three[1].width * 2) < 2 && three[1].height == three[2].height && three[0].height > three[1].height * 2)
        #expect(MediaLayout.group([1], width: 361).tiles.isEmpty)
    }

    // MARK: Sound

    @Test func theBarsFollowTheLevels() {
        #expect(MediaWave.bars([], count: 10).isEmpty)
        #expect(MediaWave.bars([50], count: 3) == [0.5, 0.5, 0.5])
        #expect(MediaWave.bars([0, 100], count: 3) == [0, 0.5, 1])
        #expect(MediaWave.bars([0, 100, 0, 20], count: 2) == [1, 0.2])
        #expect(MediaWave.bars([-5, 400], count: 2) == [0, 1])
        // Each level is the full height of one bar at least, on any width.
        #expect(MediaWave.bars([0, 0, 100, 0, 0], count: 7) == [0, 0, 0, 1, 0.5, 0, 0])
        for count in [48, 49, 73, 95, 107] {
            let bars = MediaWave.bars((0..<48).map { $0 == 31 ? 100 : 10 }, count: count)
            #expect(bars.count == count && bars.max() == 1 && bars.min() == 0.1)
        }
        let many = MediaWave.bars(Array(repeating: 30, count: 48), count: 107)
        #expect(many.count == 107 && many.allSatisfy { abs($0 - 0.3) < 0.001 })
    }
}
