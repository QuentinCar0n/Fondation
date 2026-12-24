import SwiftUI
import Testing
@testable import FondationKit

/// The cards in the conversation (#29): the room of a media is there before its bytes, and stays.
@MainActor @Suite(.serialized)
struct MediaCardTests {
    private func item(_ json: String) throws -> TurnItem {
        try JSONDecoder().decode(TurnItem.self, from: Data(#"{"id":"it1","run_id":"r1","thread_id":"t1","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":\#(json)}"#.utf8))
    }

    private func file(_ kind: String, _ more: String) -> String { #"{"media_type":"\#(kind)","hash_blake3":"9f2c","filename":"home.png","mime":"image/png","size_bytes":10\#(more)}"# }

    private func height(_ view: some View, _ width: CGFloat) -> CGFloat {
        #if os(macOS)
        let host = NSHostingController(rootView: view.frame(width: width))
        #else
        let host = UIHostingController(rootView: view.frame(width: width))
        #endif
        return host.sizeThatFits(in: CGSize(width: width, height: 10_000)).height
    }

    @Test(arguments: [320, 390, 560, 900] as [CGFloat]) func theHeightComesFromTheWidthAlone(_ width: CGFloat) throws {
        let one = try item(#"{"type":"media","media":[\#(file("image", #","width":1206,"height":2622"#))]}"#)
        let column = min(width, MediaCardMetrics.maxWidth)
        let picture = MediaLayout.single(aspect: 1206 / 2622, pixels: 1206, width: column).height
        #expect(abs(height(MediaItemCard(item: one), width) - (picture + MediaCardMetrics.lineHeight + 0.5 + 8)) < 2)
        let clip = try item(#"{"type":"media","media":[\#(file("video", #","width":1920,"height":1080,"duration_ms":42000"#))]}"#)
        let video = MediaLayout.single(aspect: 1920 / 1080, width: column).height
        #expect(abs(height(MediaItemCard(item: clip), width) - (video + MediaCardMetrics.lineHeight + 0.5 + 8)) < 2)
    }

    @Test func aSoundHasOneHeightWhateverItsState() throws {
        let long = String(repeating: "7,", count: 47) + "9"
        let full = try item(#"{"type":"media","media":[\#(file("audio", #","duration_ms":92000,"caption":"Standup","waveform":[\#(long)]"#))]}"#)
        let plain = try item(#"{"type":"media","media":[\#(file("audio", #","duration_ms":92000,"caption":"Standup""#))]}"#)
        #expect(height(MediaItemCard(item: full), 390) == height(MediaItemCard(item: plain), 390))
        let sound = MediaFile(kind: .audio, place: .daemon(MediaFileRef(baseURL: URL(string: "http://h")!, hash: "zz", filename: "a.wav", mime: "audio/wav", size: 1)),
                              filename: "a.wav", seconds: 92, caption: "Standup")
        let before = height(MediaAudioCard(file: sound, id: "x"), 390)
        MediaAudioPlayer.shared.seek(sound, to: 31)
        #expect(height(MediaAudioCard(file: sound, id: "x"), 390) == before)
        MediaAudioPlayer.shared.seek(sound, to: 0)
    }

    @Test func theTimeOfACitedSoundHasItsRoomFromTheStart() {
        var f = MediaFile(kind: .audio, place: .url(URL(filePath: "/a.mp3")), filename: "a.mp3")
        #expect(MediaAudioCard.widest(f, 0) == "00:00 of 00:00")
        #expect(MediaAudioCard.widest(f, 92) == "00:00 of 00:00")
        #expect(MediaAudioCard.widest(f, 3_723) == "1:02:03 of 1:02:03")
        f.seconds = 92
        #expect(MediaAudioCard.widest(f, 92) == "1:32 of 1:32")
    }

    @Test func aTypeOfTheFutureTakesNoRoom() throws {
        let later = try item(#"{"type":"media","media":[\#(file("model3d", ""))]}"#)
        #expect(height(MediaItemCard(item: later), 390) == 0)
        // The others of the same call still show.
        let mixed = try item(#"{"type":"media","media":[\#(file("model3d", "")),\#(file("image", #","width":40,"height":30"#))]}"#)
        #expect(height(MediaItemCard(item: mixed), 390) > 90)
    }

    @Test func theBarsFillTheWidthAndKeepThePeaks() {
        let size = CGSize(width: 285, height: 44)
        let shape = MediaWaveform.shape([0, 0, 100, 0, 0], size)
        #expect(abs(shape.boundingRect.width - 285) < 0.5 && abs(shape.boundingRect.height - 44) < 0.5)
        // Silence and a file without levels still have a line to touch.
        #expect(MediaWaveform.shape([0, 0], size).boundingRect.height == 3)
        #expect(MediaWaveform.shape([], size).boundingRect == CGRect(x: 0, y: 20.5, width: 285, height: 3))
    }

    /// A picture that arrives as the pause ends: the pause was over, and its turn is not the current one.
    @Test func theRingDoesNotComeOverAPictureThatArrived() async {
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let late = Task { await MediaWaitTurn.stands { await Task { for await _ in gate { break } }.value } }
        late.cancel()
        open.yield()
        #expect(await late.value == false)
        #expect(await MediaWaitTurn.stands {})
    }

    @Test func oneDecodedCopyServesEveryWidth() {
        func image(_ w: Int, _ h: Int) -> MediaFile {
            var f = MediaFile(kind: .image, place: .url(URL(filePath: "/a.png")), filename: "a.png")
            (f.width, f.height) = (w, h)
            return f
        }
        #expect(MediaPicture.pixels([image(4_000, 2_500)], 0) == 1_280)
        // A phone screen is a narrow picture: a small copy is sharp.
        #expect(MediaPicture.pixels([image(1_206, 2_622)], 0) <= 640)
        let several = [image(1_600, 900), image(1_600, 900), image(1_600, 900)]
        #expect(MediaPicture.pixels(several, 0) > MediaPicture.pixels(several, 1))
    }
}
