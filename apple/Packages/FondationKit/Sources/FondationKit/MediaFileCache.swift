import Foundation
import UniformTypeIdentifiers

// The bytes of the media an agent sends (#29), read by ranges through the app's own client: a video
// starts before the end of its download, a cut download goes on where it stopped, and it all works
// through the remote connection as on the local network. The hash of a file names its bytes, so a
// range is asked once and kept on disk. Players read through `MediaStream`; save and share take the
// whole file here. Contract: docs/specs/2026-12-23-artifacts-and-media.md.

/// One media file of a daemon.
public struct MediaFileRef: Hashable, Sendable {
    public let baseURL: URL
    public let hash: String
    public let filename: String
    public let mime: String
    /// 0 when the item does not say.
    public let size: Int64

    public init(baseURL: URL, hash: String, filename: String, mime: String, size: Int64) {
        self.baseURL = baseURL
        // It names a folder and a path of the daemon.
        self.hash = hash.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        self.filename = filename
        self.mime = mime
        self.size = size
    }

    /// What the daemon says of the bytes. The system does not know the MIME name of a CAF sound, and
    /// gives an MPEG-4 sound the extension of a video.
    var type: UTType? {
        switch mime {
        case "audio/x-caf": UTType("com.apple.coreaudio-format")
        case "audio/mp4": UTType("com.apple.m4a-audio")
        default: UTType(mimeType: mime).flatMap { $0.isDynamic ? nil : $0 }
        }
    }

    /// The filename, with an extension that says its type: players, Photos and the share sheet read it.
    var name: String {
        var name = (filename as NSString).lastPathComponent
        if name.isEmpty || name.hasPrefix(".") || name == "/" { name = "file" }
        guard let type, let ext = type.preferredFilenameExtension else { return name }
        let now = UTType(filenameExtension: (name as NSString).pathExtension)
        guard let now, !now.isDynamic else { return "\(name).\(ext)" }
        if let family = [UTType.image, .movie, .audio].first(where: { type.conforms(to: $0) }), !now.conforms(to: family) {
            return "\((name as NSString).deletingPathExtension).\(ext)"
        }
        return name
    }

    /// `GET /api/media/files/{hash}/{filename}`. The daemon reads the hash alone, and the address of a
    /// request that fails is written in the app's log: the real name stays out of it.
    public var url: URL {
        let ext = (name as NSString).pathExtension.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return baseURL.appending(path: "api/media/files/\(hash)/\(ext.isEmpty ? "file" : "file.\(ext)")")
    }
}

public enum MediaFileError: Error, Equatable, Sendable {
    /// The daemon no longer keeps the file.
    case gone(String)
    case refused(String)
    case offline
    /// No room on this device.
    case storage

    /// A file cited by its path, that this device does not have.
    static let elsewhere = MediaFileError.gone("This file cannot be opened from here.")

    public var message: String {
        switch self {
        case .gone(let s), .refused(let s): s
        case .offline: "The host did not answer."
        case .storage: "There is not enough space on this device."
        }
    }

    /// Asking again would get the same answer.
    var isFinal: Bool { if case .gone = self { true } else { false } }

    static func of(_ error: any Error) -> MediaFileError { error as? MediaFileError ?? .offline }
}

public actor MediaFileCache {
    public static let shared = MediaFileCache()

    /// Bytes of one range: small, so a player gets some in time on a slow link (`MediaEngine`).
    static let chunk = 128 << 10
    /// A whole file is asked by longer ranges, two at a time: more would hold back the messages of the
    /// chat, which share the remote connection.
    private static let run = 8
    private static let lanes = 2
    /// For all the whole files together: the pictures of a chat ask for theirs far ahead, and a video
    /// tapped meanwhile finds a free connection.
    static let allLanes = 4
    /// Seconds between two tries. A file that already gave bytes is worth the longer waits: the remote
    /// connection often comes back.
    private static let pauses: [Double] = [0.3, 1, 3, 5, 5, 5]

    private struct Known: Codable {
        var size: Int64
        var have = IndexSet()
    }
    private struct Answer: Sendable {
        let data: Data
        let start: Int64
        let total: Int64
        /// Kept on disk.
        var stored = false
    }
    private struct Request {
        let range: Range<Int>
        let task: Task<Answer, any Error>
    }
    /// Requests are shared by the readers of one address: the host can have another one since, and the
    /// old one answers late or never.
    private struct Source: Hashable {
        let baseURL: URL
        let hash: String
        init(_ ref: MediaFileRef) { (baseURL, hash) = (ref.baseURL, ref.hash) }
    }

    private nonisolated let folder: URL
    private let limit: Int64
    private let session: URLSession
    private let client: DaemonClient
    private let patience: Duration
    private let pause: @Sendable (Double) async -> Void
    private var known: [String: Known] = [:]
    private var running: [Source: [Request]] = [:]
    /// Whole files on their way, by hash.
    private var coming: [String: Int] = [:]
    /// By address: a host that went silent keeps its lanes until its requests end, and holds back no other.
    private var lanesTaken: [URL: Int] = [:]
    private var lanesAsked: [(id: UUID, base: URL, turn: CheckedContinuation<Void, any Error>)] = []
    /// Written since the last look at the size of the folder.
    private var written: Int64 = .max / 2

    /// `patience`: how long a read is tried again after its first failure.
    init(folder: URL? = nil, limit: Int64? = nil, session: URLSession? = nil, client: DaemonClient = .shared,
         patience: Duration = .seconds(25), pause: (@Sendable (Double) async -> Void)? = nil) {
        self.folder = folder ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "\(Bundle.main.bundleIdentifier ?? "fondation")/media", directoryHint: .isDirectory)
        #if os(iOS)
        self.limit = limit ?? 512 << 20
        #else
        self.limit = limit ?? 1 << 30
        #endif
        if let session {
            self.session = session
        } else {
            let c = URLSessionConfiguration.ephemeral
            c.urlCache = nil
            c.httpMaximumConnectionsPerHost = 6
            self.session = URLSession(configuration: c)
        }
        self.client = client
        self.patience = patience
        self.pause = pause ?? { try? await Task.sleep(for: .seconds($0)) }
    }

    // MARK: Reading

    /// The whole file when it is here already.
    public nonisolated func ready(_ ref: MediaFileRef) -> URL? {
        let url = whole(ref)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Bytes from `offset`, at most `length` and never past the end of their range. `ahead`: ranges
    /// asked at the same time for the next reads.
    func bytes(_ ref: MediaFileRef, at offset: Int64, upTo length: Int, ahead: Int = 3) async throws -> Data {
        if let url = ready(ref), let data = Self.read(url, offset, min(length, Self.chunk)) { return data }
        let size = try await size(ref)
        guard offset >= 0, offset < size, length > 0 else { return Data() }
        let index = Int(offset / Int64(Self.chunk))
        let end = min(offset + Int64(min(length, Self.chunk)), Int64(index + 1) * Int64(Self.chunk), size)
        let here = state(ref).have.contains(index) ? Self.read(part(ref), offset, Int(end - offset)) : nil
        if here == nil, state(ref).have.contains(index) { known[ref.hash] = Known(size: size) } // the system emptied the folder
        let request = here == nil ? request(ref, index) : nil
        for next in stride(from: index + 1, through: min(index + ahead, Self.count(size) - 1), by: 1)
        where !state(ref).have.contains(next) { _ = self.request(ref, next) }
        if let here { return here }
        let answer = try await request!.task.value
        let from = Int(offset - answer.start)
        guard from >= 0, from < answer.data.count else { return Data() }
        return answer.data.subdata(in: from..<min(from + Int(end - offset), answer.data.count))
    }

    /// Length of the file.
    func size(_ ref: MediaFileRef) async throws -> Int64 {
        let now = state(ref).size
        if now > 0 { return now }
        return try await request(ref, 0).task.value.total
    }

    /// The whole file, under its own name. `progress` goes from what is already here to 1.
    public func file(_ ref: MediaFileRef, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        if let url = ready(ref) {
            touch(ref)
            progress?(1)
            return url
        }
        if let other = sameFile(ref) { return other }
        coming[ref.hash, default: 0] += 1
        defer { coming[ref.hash] = coming[ref.hash].flatMap { $0 > 1 ? $0 - 1 : nil } }
        let size = try await size(ref)
        progress?(share(ref, size))
        var gaps = missing(ref, size)
        // Parts can leave meanwhile, when the person clears the caches: they come again.
        while !gaps.isEmpty {
            try await withThrowingTaskGroup(of: Void.self) { group in
                var runs = gaps[...]
                for _ in 0..<Self.lanes { if let r = runs.popFirst() { group.addTask { try await self.fill(ref, r) } } }
                while try await group.next() != nil {
                    progress?(share(ref, size))
                    if let r = runs.popFirst() { group.addTask { try await self.fill(ref, r) } }
                }
            }
            gaps = ready(ref) == nil ? missing(ref, size) : []
        }
        guard let url = ready(ref) else { throw MediaFileError.storage }
        progress?(1)
        return url
    }

    /// Waits until every part of `range` is on disk.
    private func fill(_ ref: MediaFileRef, _ range: Range<Int>) async throws {
        try await takeLane(ref.baseURL)
        defer { freeLane(ref.baseURL) }
        var at = range.lowerBound
        while at < range.upperBound {
            try Task.checkCancellation()
            if ready(ref) != nil { return }
            let have = state(ref).have
            if have.contains(at) {
                at += 1
                continue
            }
            let request: Request
            let asked = running[Source(ref)] ?? []
            if let busy = asked.first(where: { $0.range.contains(at) }) {
                request = busy
            } else {
                let end = (at..<range.upperBound).first { i in have.contains(i) || asked.contains { $0.range.contains(i) } }
                request = start(ref, at..<(end ?? range.upperBound))
            }
            guard try await request.task.value.stored else { throw MediaFileError.storage }
            at = request.range.upperBound
        }
    }

    private func takeLane(_ base: URL) async throws {
        guard lanesTaken[base, default: 0] >= Self.allLanes else { return lanesTaken[base, default: 0] += 1 }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { lanesAsked.append((id, base, $0)) }
        } onCancel: {
            Task { await self.leaveQueue(id) }
        }
    }

    /// The lane goes to the one that waits for the longest time.
    private func freeLane(_ base: URL) {
        if let i = lanesAsked.firstIndex(where: { $0.base == base }) { return lanesAsked.remove(at: i).turn.resume() }
        lanesTaken[base, default: 1] -= 1
    }

    private func leaveQueue(_ id: UUID) {
        guard let i = lanesAsked.firstIndex(where: { $0.id == id }) else { return }
        lanesAsked.remove(at: i).turn.resume(throwing: CancellationError())
    }

    private func missing(_ ref: MediaFileRef, _ size: Int64) -> [Range<Int>] {
        var gaps = IndexSet(integersIn: 0..<Self.count(size))
        gaps.subtract(state(ref).have)
        return gaps.rangeView.flatMap { gap in
            stride(from: gap.lowerBound, to: gap.upperBound, by: Self.run).map { $0..<min($0 + Self.run, gap.upperBound) }
        }
    }

    private func share(_ ref: MediaFileRef, _ size: Int64) -> Double {
        if ready(ref) != nil { return 1 }
        return Double(state(ref).have.count) / Double(max(Self.count(size), 1))
    }

    /// Bytes of the file on this device.
    func kept(_ ref: MediaFileRef) async -> Int {
        if ready(ref) != nil { return Int(state(ref).size) }
        return min(state(ref).have.count * Self.chunk, Int(state(ref).size))
    }

    private static func count(_ size: Int64) -> Int { Int((size + Int64(chunk) - 1) / Int64(chunk)) }

    /// The person opens the file: it is the last one to go when room is needed.
    nonisolated func touch(_ ref: MediaFileRef) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: home(ref).path)
    }

    // MARK: Requests

    private func request(_ ref: MediaFileRef, _ index: Int) -> Request {
        running[Source(ref)]?.first { $0.range.contains(index) } ?? start(ref, index..<(index + 1))
    }

    private func start(_ ref: MediaFileRef, _ range: Range<Int>) -> Request {
        let request = Request(range: range, task: Task { try await self.load(ref, range) })
        running[Source(ref), default: []].append(request)
        return request
    }

    private func load(_ ref: MediaFileRef, _ range: Range<Int>) async throws -> Answer {
        defer {
            running[Source(ref)]?.removeAll { $0.range == range }
            if running[Source(ref)]?.isEmpty == true { running[Source(ref)] = nil }
        }
        let size = state(ref).size
        let from = Int64(range.lowerBound) * Int64(Self.chunk)
        let asked = Int64(range.upperBound) * Int64(Self.chunk) - 1
        var answer = try await ask(ref, from, size > 0 ? min(asked, size - 1) : asked)
        answer.stored = store(ref, answer)
        return answer
    }

    private func ask(_ ref: MediaFileRef, _ from: Int64, _ to: Int64) async throws -> Answer {
        var tries = 0
        var end: ContinuousClock.Instant?
        while true {
            do { return try await askOnce(ref, from, to) } catch let e as MediaFileError where e != .offline {
                throw e
            } catch {
                // Counted from the first failure: a long answer cut near its end, or the app put to sleep
                // in the middle of it, is worth another try.
                let last = end ?? ContinuousClock.now + patience
                end = last
                guard tries < (state(ref).have.isEmpty ? 3 : Self.pauses.count), .now < last else { throw MediaFileError.offline }
                // After a long time in the background, the system may have closed the app's end of the tunnel.
                if ref.baseURL.host() == "127.0.0.1", let port = ref.baseURL.port {
                    Task { @MainActor in AccountStore.shared.repairTunnel(port: port, reconnect: false) }
                }
                await pause(Self.pauses[tries])
                tries += 1
            }
        }
    }

    private func askOnce(_ ref: MediaFileRef, _ from: Int64, _ to: Int64) async throws -> Answer {
        var request = URLRequest(url: ref.url)
        request.setValue("bytes=\(from)-\(to)", forHTTPHeaderField: "Range")
        let (data, response) = try await client.data(for: request, via: session)
        let status = DaemonClient.status(response)
        switch status {
        case 206:
            let total = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range")?
                .split(separator: "/").last.flatMap { Int64($0) } ?? 0
            guard total > 0, Int64(data.count) == min(to, total - 1) - from + 1 else { throw MediaFileError.offline }
            return Answer(data: data, start: from, total: total)
        case 200: return Answer(data: data, start: 0, total: Int64(data.count))
        case 404: throw MediaFileError.gone(DaemonClient.errorText(data) ?? "This file is no longer kept.")
        case 0, 500...: throw MediaFileError.offline
        default: throw MediaFileError.refused(DaemonClient.errorText(data) ?? "The host refused this file.")
        }
    }

    // MARK: Disk

    // <folder>/<hash>/part and map while ranges are missing, then <folder>/<hash>/whole/<name>.
    private nonisolated func home(_ ref: MediaFileRef) -> URL { folder.appending(path: ref.hash.isEmpty ? "0" : ref.hash, directoryHint: .isDirectory) }
    private nonisolated func whole(_ ref: MediaFileRef) -> URL { home(ref).appending(path: "whole", directoryHint: .isDirectory).appending(path: ref.name) }
    private nonisolated func part(_ ref: MediaFileRef) -> URL { home(ref).appending(path: "part") }
    private nonisolated func map(_ ref: MediaFileRef) -> URL { home(ref).appending(path: "map") }

    private func state(_ ref: MediaFileRef) -> Known {
        if let k = known[ref.hash] { return k }
        var k = Known(size: ref.size)
        if FileManager.default.fileExists(atPath: part(ref).path), let data = try? Data(contentsOf: map(ref)),
           let saved = try? JSONDecoder().decode(Known.self, from: data), ref.size == 0 || saved.size == ref.size {
            k = saved
        }
        known[ref.hash] = k
        return k
    }

    /// False when the disk refused: the bytes still go to who asked them.
    private func store(_ ref: MediaFileRef, _ answer: Answer) -> Bool {
        let fm = FileManager.default
        var k = state(ref)
        // The person or the system can clear the caches at any time: what was here is not anymore.
        if k.size != answer.total || !FileManager.default.fileExists(atPath: part(ref).path) { k = Known(size: answer.total) }
        known[ref.hash] = k
        if ready(ref) != nil { return true }
        do {
            try fm.createDirectory(at: home(ref), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: part(ref).path) { try Data().write(to: part(ref)) }
            let file = try FileHandle(forUpdating: part(ref))
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(answer.start))
            try file.write(contentsOf: answer.data)
            let step = Int64(Self.chunk), end = answer.start + Int64(answer.data.count)
            let first = Int((answer.start + step - 1) / step), last = end == k.size ? Self.count(k.size) : Int(end / step)
            if last > first { k.have.insert(integersIn: first..<last) }
            if k.have.count == Self.count(k.size) {
                try fm.createDirectory(at: whole(ref).deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: part(ref), to: whole(ref))
                try? fm.removeItem(at: map(ref))
                known[ref.hash] = nil
            } else {
                try JSONEncoder().encode(k).write(to: map(ref), options: .atomic)
                known[ref.hash] = k
            }
        } catch {
            FondationLog.failure(.persistence, "media.store", error)
            return false
        }
        written += Int64(answer.data.count)
        if written > limit / 16 { trim(keeping: ref.hash) }
        return true
    }

    /// The same bytes sent under another name.
    private func sameFile(_ ref: MediaFileRef) -> URL? {
        let fm = FileManager.default
        let url = whole(ref)
        guard let other = try? fm.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil).first,
              (try? fm.linkItem(at: other, to: url)) != nil else { return nil }
        return url
    }

    private static func read(_ url: URL, _ offset: Int64, _ length: Int) -> Data? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: UInt64(max(offset, 0)))) != nil else { return nil }
        return (try? file.read(upToCount: length)) ?? Data()
    }

    /// Deletes the files that were not opened for the longest time until the folder fits its limit, but
    /// never one that is on its way. A player that still reads one asks its bytes again.
    func trim(keeping hash: String) {
        written = 0
        let busy = Set(running.keys.map { $0.hash } + coming.keys + [hash])
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .contentModificationDateKey]
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: folder.appending(path: hash).path)
        var all = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []).map { home in
            var size: Int64 = 0
            for case let file as URL in fm.enumerator(at: home, includingPropertiesForKeys: Array(keys)) ?? .init() {
                size += Int64((try? file.resourceValues(forKeys: keys).totalFileAllocatedSize) ?? 0)
            }
            return (home: home, size: size, date: (try? home.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast)
        }
        var total = all.reduce(0) { $0 + $1.size }
        all.sort { $0.date < $1.date }
        for old in all where total > limit && !busy.contains(old.home.lastPathComponent) {
            guard (try? fm.removeItem(at: old.home)) != nil else { continue }
            known[old.home.lastPathComponent] = nil
            total -= old.size
        }
    }
}
