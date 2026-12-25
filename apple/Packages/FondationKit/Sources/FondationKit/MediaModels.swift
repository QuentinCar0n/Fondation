import Foundation
import SwiftUI

// What the media cards show (#29): the files of a `media` item, and the sounds and videos cited in a
// message. Contract: docs/specs/2026-12-23-artifacts-and-media.md.

struct MediaFile: Hashable, Identifiable, Sendable {
    enum Kind: Sendable { case image, video, audio }

    enum Place: Hashable, Sendable {
        /// Kept by the daemon, read by ranges.
        case daemon(MediaFileRef)
        /// A file of this device, or a web address.
        case url(URL)
        /// A path of the host, as the message cites it. This device does not have the file.
        case host(String)
    }

    let kind: Kind
    let place: Place
    let filename: String
    var width = 0
    var height = 0
    /// 0 when nobody said.
    var seconds: Double = 0
    var caption: String?
    var alt: String?
    /// Still picture of a video.
    var poster: MediaFileRef?
    /// Loudness from start to end, 0 to 100.
    var waveform: [Int] = []

    /// The same bytes are the same file: a sound sent twice goes on where it was left.
    var id: String {
        switch place {
        case .daemon(let ref): ref.hash
        case .url(let url): url.absoluteString
        case .host(let path): path
        }
    }

    /// Width over height.
    var aspect: CGFloat {
        guard width > 0, height > 0 else { return kind == .video ? 16 / 9 : 4 / 3 }
        return CGFloat(width) / CGFloat(height)
    }

    /// The caption, else the name of the file without its extension.
    var title: String {
        if let caption, !caption.isEmpty { return caption }
        let stem = (filename as NSString).deletingPathExtension
        return stem.isEmpty ? filename : stem
    }

    /// Contract: `alt`, else the caption, else the filename.
    var spoken: String { [alt, caption].compactMap { $0 }.first { !$0.isEmpty } ?? filename }
}

extension MediaFile {
    /// Nil for a type this version does not know.
    init?(_ dto: MediaFileDTO, base: URL) {
        switch dto.mediaType {
        case "image": kind = .image
        case "video": kind = .video
        case "audio": kind = .audio
        default: return nil
        }
        func ref(_ hash: String, _ name: String, _ mime: String, _ size: UInt64) -> MediaFileRef {
            MediaFileRef(baseURL: base, hash: hash, filename: name, mime: mime, size: Int64(clamping: size))
        }
        place = .daemon(ref(dto.hashBlake3, dto.filename, dto.mime, dto.sizeBytes))
        filename = dto.filename
        width = dto.width ?? 0
        height = dto.height ?? 0
        seconds = Double(dto.durationMs ?? 0) / 1_000
        caption = dto.caption
        alt = dto.alt
        poster = dto.poster.map { ref($0.hashBlake3, $0.filename, $0.mime, $0.sizeBytes) }
        waveform = dto.waveform
    }

    /// A sound or a video cited in a message, `![name](target)`. Nil for anything else.
    static func cited(_ source: MarkdownMediaSource, name: String) -> MediaFile? {
        let place: Place
        switch source {
        case .web(let url), .local(let url): place = .url(url)
        case .host(let path): place = .host(path)
        case .media: return nil
        }
        let kind: Kind
        switch (source.fileName as NSString).pathExtension.lowercased() {
        case "mp4", "mov", "m4v", "webm": kind = .video
        case "mp3", "m4a", "wav", "aac", "aif", "aiff", "caf", "flac", "ogg", "opus": kind = .audio
        default: return nil
        }
        return MediaFile(kind: kind, place: place, filename: source.fileName, caption: name)
    }

    /// Only the host has the file, and it gives no sound and no video by their path.
    var isElsewhere: Bool { if case .host = place { true } else { false } }

    /// What a person can copy of a file cited in a message: a path, or a web address.
    var address: (text: String, isPath: Bool)? {
        switch place {
        case .daemon: nil
        case .url(let url): url.isFileURL ? (url.path, true) : (url.absoluteString, false)
        case .host(let path): (path, true)
        }
    }

    /// The same file, under the name of its item when it has none.
    func named(_ name: String?) -> MediaFile {
        guard caption?.isEmpty ?? true, let name, !name.isEmpty else { return self }
        var out = self
        out.caption = name
        return out
    }

    /// The cards of one item: its images together, each video and sound alone.
    static func cards(_ files: [MediaFile]) -> [[MediaFile]] {
        files.reduce(into: []) { out, file in
            if file.kind == .image, out.last?.last?.kind == .image { out[out.count - 1].append(file) } else { out.append([file]) }
        }
    }
}

enum MediaTime {
    /// 0:42, 12:05, 1:02:03.
    static func text(_ seconds: Double) -> String {
        let s = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
        let tail = String(format: "%02d", s % 60)
        return s < 3_600 ? "\(s / 60):\(tail)" : "\(s / 3_600):\(String(format: "%02d", s / 60 % 60)):\(tail)"
    }

    /// "1 minute, 32 seconds".
    static func spoken(_ seconds: Double) -> String {
        Duration.seconds(seconds.isFinite ? max(0, seconds.rounded(.down)) : 0).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }

    /// What the line of a card says at its end: the length, and the position once there is one.
    static func detail(at position: Double, of length: Double, _ format: (Double) -> String = text) -> String? {
        guard length > 0 else { return position > 0 ? format(position) : nil }
        // A length shown as 1:32 is never passed by its own position.
        return position >= 1 ? "\(format(min(position, length))) of \(format(length))" : format(length)
    }
}

// MARK: - Geometry

/// Sizes that come from the width alone, so the row has its height before anything loads.
enum MediaLayout {
    static let gap: CGFloat = 2
    static let maxHeight: CGFloat = 420
    /// Room for the message and its Retry button.
    static let minHeight: CGFloat = 96
    /// Pictures on the card. The line under them has the count, the viewer has the rest.
    static let shown = 4

    /// One picture or video, whole: never cropped, and an image never larger than its own pixels.
    static func single(aspect: CGFloat, pixels: Int = 0, width: CGFloat) -> (height: CGFloat, size: CGSize) {
        let aspect = min(max(aspect, 0.05), 20), limit = min(width * 1.1, maxHeight)
        var w = pixels > 0 ? min(width, CGFloat(pixels)) : width
        var h = w / aspect
        if h > limit { (w, h) = (limit * aspect, limit) }
        return (max(h, minHeight).rounded(), CGSize(width: w, height: h))
    }

    /// The places of several pictures. Tall ones (phone screens) stand side by side, whole. The others
    /// fill the width: two next to each other, one large and two small, or four.
    static func group(_ aspects: [CGFloat], width w: CGFloat) -> (height: CGFloat, tiles: [CGRect]) {
        let shown = aspects.prefix(shown).map { min(max($0, 0.05), 20) }, n = shown.count
        guard n > 1, w > gap * 3 else { return (0, []) }
        if shown.allSatisfy({ $0 < 0.8 }) {
            let room = w - gap * CGFloat(n - 1)
            let h = min(room / shown.reduce(0, +), w * 0.9, maxHeight).rounded(.down)
            let widths = shown.map { h * $0 }
            var x = (w - widths.reduce(0, +) - gap * CGFloat(n - 1)) / 2
            return (h, widths.map { tile in
                defer { x += tile + gap }
                return CGRect(x: x, y: 0, width: tile, height: h)
            })
        }
        func grid(_ h: CGFloat, _ first: CGFloat, _ cells: [(x: Int, y: Int, tall: Bool)]) -> (CGFloat, [CGRect]) {
            let h = h.rounded(), left = ((w - gap) * first).rounded(), half = (h - gap) / 2
            return (h, cells.map { c in
                CGRect(x: c.x == 0 ? 0 : left + gap, y: c.y == 0 ? 0 : half + gap, width: c.x == 0 ? left : w - gap - left, height: c.tall ? h : half)
            })
        }
        switch n {
        case 2:
            let mean = (shown[0] + shown[1]) / 2
            return grid(min(max(w / 2 / mean, w * 0.36), w * 0.6, maxHeight), 0.5, [(0, 0, true), (1, 0, true)])
        case 3: return grid(min(w * 0.55, maxHeight), 2 / 3, [(0, 0, true), (1, 0, false), (1, 1, false)])
        default: return grid(min(w * 0.75, maxHeight), 0.5, [(0, 0, false), (1, 0, false), (0, 1, false), (1, 1, false)])
        }
    }
}

/// The place of one picture or video. The first view fills it, the others get the picture's own place.
struct MediaSingleFrame: Layout {
    let aspect: CGFloat
    var pixels = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 340, height: 0)).width
        return CGSize(width: width, height: MediaLayout.single(aspect: aspect, pixels: pixels, width: width).height)
    }

    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let size = MediaLayout.single(aspect: aspect, pixels: pixels, width: b.width).size
        for (i, view) in subviews.enumerated() {
            view.place(at: CGPoint(x: b.midX, y: b.midY), anchor: .center, proposal: ProposedViewSize(i == 0 ? b.size : size))
        }
    }
}

/// The places of the pictures sent together.
struct MediaGroupFrame: Layout {
    let aspects: [CGFloat]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 340, height: 0)).width
        return CGSize(width: width, height: MediaLayout.group(aspects, width: width).height)
    }

    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, r) in zip(subviews, MediaLayout.group(aspects, width: b.width).tiles) {
            view.place(at: CGPoint(x: b.minX + r.minX, y: b.minY + r.minY), proposal: ProposedViewSize(r.size))
        }
    }
}

// MARK: - Sound

enum MediaWave {
    /// `count` bars from the levels of the file, 0 to 1, with a smooth line between two levels.
    static func bars(_ levels: [Int], count: Int) -> [CGFloat] {
        guard !levels.isEmpty, count > 0 else { return [] }
        let v = levels.map { CGFloat(min(max($0, 0), 100)) / 100 }
        guard count > 1, v.count > 1 else { return Array(repeating: v[0], count: count) }
        if count < v.count {
            // Fewer bars than levels: each one keeps the loudest of its part, so no peak is lost.
            return (0..<count).map { i in
                let from = i * v.count / count, to = max(from + 1, (i + 1) * v.count / count)
                return v[from..<to].max() ?? 0
            }
        }
        // More bars than levels: each level has a bar of its own, with a straight line to the next one.
        let bar = v.indices.map { Int((CGFloat($0 * (count - 1)) / CGFloat(v.count - 1)).rounded()) }
        var all = Array(repeating: v[0], count: count)
        for i in 1..<v.count {
            let from = bar[i - 1], length = CGFloat(bar[i] - from)
            for b in from...bar[i] { all[b] = v[i - 1] + (v[i] - v[i - 1]) * CGFloat(b - from) / length }
        }
        return all
    }
}
