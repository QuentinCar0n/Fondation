import AVFoundation
import Foundation
import Testing
@testable import FondationKit

/// Players read a media file through the app's client, by ranges (#29).
@Suite(.serialized)
struct MediaStreamTests {
    @Test func aSoundIsReadWithoutBeingDownloadedFirst() async throws {
        let bench = MediaBench()
        let data = MediaSamples.wave(seconds: 1_200)
        let ref = bench.file("50a1", data, name: "note.wav", mime: "audio/wav")
        let asset = MediaStream.asset(ref, cache: bench.cache)
        #expect(asset.url.scheme == MediaStream.scheme)
        #expect(abs(try await asset.load(.duration).seconds - 1_200) < 0.1)
        #expect(try await asset.load(.isPlayable))
        // What the header needs, not the file.
        let kept = await bench.cache.kept(ref)
        #expect(kept < data.count / 4)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.volume = 0
        await player.seek(to: CMTime(seconds: 1_100, preferredTimescale: 600))
        try await wait { item.status == .readyToPlay }
        #expect(abs(player.currentTime().seconds - 1_100) < 0.5)
        player.replaceCurrentItem(with: nil)
    }

    @Test func aVideoGivesItsPictures() async throws {
        let bench = MediaBench()
        let ref = bench.file("71de0", try await MediaSamples.video(seconds: 2), name: "demo.mp4", mime: "video/mp4")
        let asset = MediaStream.asset(ref, cache: bench.cache)
        let size = try await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize)
        #expect(size == CGSize(width: 160, height: 90))
        let maker = AVAssetImageGenerator(asset: asset)
        let picture = try await maker.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image
        #expect(picture.width == 160)
    }

    @Test func aFileThatIsGoneSaysWhy() async throws {
        let bench = MediaBench()
        let ref = MediaFileRef(baseURL: URL(string: "http://\(bench.host)")!, hash: "dead", filename: "x.mp4", mime: "video/mp4", size: 100)
        let asset = MediaStream.asset(ref, cache: bench.cache)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        try await wait { item.status == .failed }
        #expect(MediaStream.failure(of: asset) == .gone("This file is no longer kept."))
        player.replaceCurrentItem(with: nil)
    }

    @Test func aWholeFilePlaysFromTheDisk() async throws {
        let bench = MediaBench()
        let ref = bench.file("50a2", MediaSamples.wave(seconds: 1), name: "note.wav", mime: "audio/wav")
        let here = try await bench.cache.file(ref)
        #expect(MediaStream.asset(ref, cache: bench.cache).url == here)
    }

    private func wait(_ done: () -> Bool) async throws {
        var patience = MediaPatience()
        while !done(), try await patience.more() {}
        #expect(done())
    }
}

/// Small media files, made on the spot.
enum MediaSamples {
    /// Mono, 16 bits, 8 kHz: a quiet tone.
    static func wave(seconds: Int) -> Data {
        let rate = 8_000, count = rate * seconds
        var d = Data("RIFF".utf8)
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        put(UInt32(36 + count * 2)); d.append(Data("WAVEfmt ".utf8))
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        d.append(Data("data".utf8)); put(UInt32(count * 2))
        let second = (0..<rate).map { Int16(sin(Double($0) * 440 * 2 * .pi / Double(rate)) * 2_000) }
        for _ in 0..<seconds { second.withUnsafeBytes { d.append(contentsOf: $0) } }
        return d
    }

    /// 160 by 90, 10 pictures a second, H.264.
    static func video(seconds: Int) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 90])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for i in 0..<(seconds * 10) {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 160, 90, kCVPixelFormatType_32BGRA, nil, &made)
            guard let buffer = made else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(i * 9 % 256), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            var patience = MediaPatience()
            while !input.isReadyForMoreMediaData, writer.status == .writing, try await patience.more() {}
            guard input.isReadyForMoreMediaData else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return try Data(contentsOf: url)
    }
}
