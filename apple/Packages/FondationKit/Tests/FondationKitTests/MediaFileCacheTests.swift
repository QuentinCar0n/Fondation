import AVFoundation
import Foundation
import Testing
@testable import FondationKit

/// A daemon that serves one set of files by ranges, as `GET /api/media/files/{hash}/{name}` does.
final class MediaServerStub: URLProtocol, @unchecked Sendable {
    struct Host {
        var files: [String: Data] = [:]
        /// Every range asked, by hash, in order.
        var asked: [(hash: String, range: String)] = []
        /// Answers cut before their end, one use each.
        var cuts = 0
        /// Answers the whole file whatever the range.
        var ignoresRanges = false
        /// Seconds before each answer. Requests wait side by side, as on a real connection, and a host
        /// that is back answers at once the ones that wait.
        var delay: TimeInterval = 0
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var hosts: [String: Host] = [:]

    static func with<T>(_ host: String, _ body: (inout Host) -> T) -> T {
        lock.withLock { body(&hosts[host, default: Host()]) }
    }

    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [MediaServerStub.self]
        return URLSession(configuration: c)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    /// Touched on the thread of the session's protocols only.
    private var stopped = false
    override func stopLoading() { stopped = true }

    override func startLoading() {
        guard let url = request.url, let host = url.host() else { return }
        let hash = url.pathComponents.dropLast().last ?? ""
        let range = request.value(forHTTPHeaderField: "Range") ?? ""
        let (data, cut, whole, delay) = Self.with(host) { h -> (Data?, Bool, Bool, TimeInterval) in
            h.asked.append((hash, range))
            let cut = h.cuts > 0
            if cut { h.cuts -= 1 }
            return (h.files[hash], cut, h.ignoresRanges, h.delay)
        }
        guard delay > 0, let loop = CFRunLoopGetCurrent() else { return answer(url, hash, range, data, cut, whole) }
        let me = UncheckedBox(self), here = UncheckedBox(loop)
        Self.wait(host, delay) {
            CFRunLoopPerformBlock(here.value, CFRunLoopMode.commonModes.rawValue) {
                if !me.value.stopped { me.value.answer(url, hash, range, data, cut, whole) }
            }
            CFRunLoopWakeUp(here.value)
        }
    }

    private static func wait(_ host: String, _ delay: TimeInterval, since start: Date = .now, _ done: @escaping @Sendable () -> Void) {
        let left = min(delay, with(host) { $0.delay }) + start.timeIntervalSinceNow
        guard left > 0 else { return done() }
        DispatchQueue.global().asyncAfter(deadline: .now() + min(left, 0.02)) { wait(host, delay, since: start, done) }
    }

    private func answer(_ url: URL, _ hash: String, _ range: String, _ data: Data?, _ cut: Bool, _ whole: Bool) {
        guard let data else { return answer(url, 404, [:], Data(#"{"error":"This file is no longer kept.","reason":"not-found"}"#.utf8)) }
        let ends = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
        guard !whole, ends.count == 2 else { return answer(url, 200, ["Content-Length": "\(data.count)"], data) }
        guard ends[0] < data.count else { return answer(url, 416, ["Content-Range": "bytes */\(data.count)"], Data()) }
        let last = min(ends[1], data.count - 1)
        let part = data.subdata(in: ends[0]..<(last + 1))
        let headers = ["Content-Range": "bytes \(ends[0])-\(last)/\(data.count)", "Content-Length": "\(part.count)"]
        if cut {
            send(url, 206, headers, part.prefix(part.count / 2))
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        } else {
            answer(url, 206, headers, part)
        }
    }

    private func send(_ url: URL, _ code: Int, _ headers: [String: String], _ body: Data) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
    }

    private func answer(_ url: URL, _ code: Int, _ headers: [String: String], _ body: Data) {
        send(url, code, headers, body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// A cache in its own folder, in front of its own stub daemon.
struct MediaBench {
    let host = "m\(UUID().uuidString.prefix(8).lowercased())"
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("media-\(UUID().uuidString)")
    let cache: MediaFileCache

    init(limit: Int64 = 1 << 30, patience: Duration = .seconds(25)) {
        cache = MediaFileCache(folder: folder, limit: limit, session: MediaServerStub.session(), client: DaemonClient(), patience: patience, pause: { _ in })
    }

    func file(_ hash: String, _ data: Data, name: String = "clip.mp4", mime: String = "video/mp4", size: Int64? = nil) -> MediaFileRef {
        MediaServerStub.with(host) { $0.files[hash] = data }
        return MediaFileRef(baseURL: URL(string: "http://\(host)")!, hash: hash, filename: name, mime: mime, size: size ?? Int64(data.count))
    }

    var asked: [String] { MediaServerStub.with(host) { $0.asked.map(\.range) } }
}

/// No sound goes faster than the clock, however slow the machine is.
struct MediaClock {
    private let start = ContinuousClock.now
    /// The most seconds a sound can have moved since.
    var most: Double { (ContinuousClock.now - start) / .seconds(1) + 0.5 }
}

/// How long a test waits for what the player or the server does. The system says it on the main thread,
/// and the views of the other tests can hold that thread for half a minute: the limit is only for what
/// never comes.
struct MediaPatience {
    private let end = ContinuousClock.now + .seconds(120)
    private var rounds = 0

    /// A short pause, then true while it is worth another look. A thread that was held all this time
    /// still gets its looks.
    mutating func more() async throws -> Bool {
        guard rounds < 400 || .now < end else { return false }
        rounds += 1
        try await Task.sleep(for: .milliseconds(25))
        return true
    }
}

struct MediaFileCacheTests {
    private let chunk = MediaFileCache.chunk

    private func bytes(_ count: Int, seed: Int = 0) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 31) &+ ($0 >> 8) &+ seed) })
    }

    /// The address of a request that fails is written in the app's log.
    @Test func theAddressCarriesTheHashAndNeverTheName() {
        let base = URL(string: "http://127.0.0.1:47800")!
        for name in ["first hike.mp4", "été #1?.mp4", "a/b.mp4", "", "..", "x.mp4/../../../secret", "clip.txt"] {
            let ref = MediaFileRef(baseURL: base, hash: "ab12", filename: name, mime: "video/mp4", size: 1)
            #expect(ref.url.absoluteString == "http://127.0.0.1:47800/api/media/files/ab12/file.mp4")
        }
        // A hash is letters and digits: it can leave neither its folder nor its address.
        #expect(MediaFileRef(baseURL: base, hash: "../ab/12", filename: "a.mp4", mime: "video/mp4", size: 1).hash == "ab12")
    }

    /// Every type the daemon keeps (`crates/fondation-remote/src/media.rs`) is one the players and Photos know.
    @Test(arguments: [
        ("image/png", "png"), ("image/jpeg", "jpeg"), ("image/gif", "gif"), ("image/webp", "webp"), ("image/heic", "heic"),
        ("image/avif", "avif"), ("image/tiff", "tiff"), ("image/bmp", "bmp"), ("video/mp4", "mp4"), ("video/quicktime", "mov"),
        ("audio/mpeg", "mp3"), ("audio/mp4", "m4a"), ("audio/aac", "aac"), ("audio/wav", "wav"), ("audio/aiff", "aiff"),
        ("audio/flac", "flac"), ("audio/x-caf", "caf"),
    ]) func everyTypeOfTheDaemonHasAnExtension(_ mime: String, _ ext: String) {
        let ref = MediaFileRef(baseURL: URL(string: "http://h")!, hash: "a", filename: "a", mime: mime, size: 1)
        #expect(ref.name == "a.\(ext)")
        let family = mime.split(separator: "/")[0]
        #expect(ref.type?.conforms(to: family == "image" ? .image : family == "video" ? .movie : .audio) == true)
    }

    @Test func aReadAsksOneRangeAndTheNextOneComesFromTheDisk() async throws {
        let bench = MediaBench()
        let data = bytes(chunk * 3 + 100)
        let ref = bench.file("aa", data)
        let first = try await bench.cache.bytes(ref, at: 10, upTo: 50, ahead: 0)
        #expect(first == data.subdata(in: 10..<60))
        #expect(bench.asked == ["bytes=0-\(chunk - 1)"])
        let again = try await bench.cache.bytes(ref, at: 40, upTo: 1_000, ahead: 0)
        #expect(again == data.subdata(in: 40..<1_040))
        #expect(bench.asked.count == 1)
        // The end of the file: a short last part, asked with its own end.
        let last = try await bench.cache.bytes(ref, at: Int64(chunk * 3 + 20), upTo: 4_096, ahead: 0)
        #expect(last == data.suffix(80))
        #expect(bench.asked.last == "bytes=\(chunk * 3)-\(data.count - 1)")
    }

    @Test func aReadStopsAtTheEndOfItsPart() async throws {
        let bench = MediaBench()
        let data = bytes(chunk * 2)
        let ref = bench.file("ab", data)
        let part = try await bench.cache.bytes(ref, at: Int64(chunk - 10), upTo: 500, ahead: 0)
        #expect(part == data.subdata(in: (chunk - 10)..<chunk))
        #expect(try await bench.cache.bytes(ref, at: Int64(data.count), upTo: 10, ahead: 0).isEmpty)
        // Lengths a player may ask.
        #expect(try await bench.cache.bytes(ref, at: 5, upTo: .max, ahead: 0) == data.subdata(in: 5..<chunk))
        #expect(try await bench.cache.bytes(ref, at: 5, upTo: 0, ahead: 0).isEmpty)
        _ = try await bench.cache.file(ref)
        #expect(try await bench.cache.bytes(ref, at: 5, upTo: .max, ahead: 0) == data.subdata(in: 5..<(5 + chunk)))
    }

    @Test func aCutAnswerIsAskedAgain() async throws {
        let bench = MediaBench()
        let data = bytes(chunk)
        let ref = bench.file("ac", data)
        MediaServerStub.with(bench.host) { $0.cuts = 2 }
        #expect(try await bench.cache.bytes(ref, at: 0, upTo: chunk, ahead: 0) == data)
        #expect(bench.asked.count == 3)
    }

    @Test func aFileThatIsGoneSaysSoAtOnce() async throws {
        let bench = MediaBench()
        let ref = MediaFileRef(baseURL: URL(string: "http://\(bench.host)")!, hash: "dead", filename: "x.mp4", mime: "video/mp4", size: 10)
        await #expect(throws: MediaFileError.gone("This file is no longer kept.")) {
            _ = try await bench.cache.bytes(ref, at: 0, upTo: 10, ahead: 0)
        }
        #expect(bench.asked.count == 1)
    }

    /// A long answer cut near its end, or the app put to sleep in the middle of it.
    @Test func aReadThatFailsLateIsTriedAgain() async throws {
        let bench = MediaBench(patience: .milliseconds(50))
        let data = bytes(100)
        let ref = bench.file("a1", data)
        MediaServerStub.with(bench.host) { ($0.cuts, $0.delay) = (1, 0.2) }
        #expect(try await bench.cache.bytes(ref, at: 0, upTo: 100, ahead: 0) == data)
        #expect(bench.asked.count == 2)
    }

    @Test func aLostConnectionEndsAsOffline() async throws {
        let bench = MediaBench()
        let ref = bench.file("ad", bytes(100))
        MediaServerStub.with(bench.host) { $0.cuts = 50 }
        await #expect(throws: MediaFileError.offline) { _ = try await bench.cache.bytes(ref, at: 0, upTo: 10, ahead: 0) }
    }

    @Test func theWholeFileKeepsWhatIsAlreadyHereAndItsName() async throws {
        let bench = MediaBench()
        let data = bytes(chunk * 5 + 7)
        let ref = bench.file("ae", data, name: "First hike.mp4")
        _ = try await bench.cache.bytes(ref, at: Int64(chunk * 2), upTo: 10, ahead: 0)
        #expect(bench.cache.ready(ref) == nil)
        let steps = Steps()
        let url = try await bench.cache.file(ref) { steps.add($0) }
        #expect(url.lastPathComponent == "First hike.mp4")
        #expect(try Data(contentsOf: url) == data)
        #expect(bench.cache.ready(ref) == url)
        #expect(steps.all.last == 1 && steps.all == steps.all.sorted())
        // The part read before is not asked twice.
        #expect(!bench.asked.dropFirst().contains { $0.contains("bytes=\(chunk * 2)-") })
        let count = bench.asked.count
        _ = try await bench.cache.file(ref)
        #expect(try await bench.cache.bytes(ref, at: 3, upTo: 9, ahead: 0) == data.subdata(in: 3..<12))
        #expect(bench.asked.count == count)
    }

    @Test func aDownloadCutHalfwayGoesOnInANewCache() async throws {
        let bench = MediaBench()
        let data = bytes(chunk * 40)
        let ref = bench.file("af", data)
        for part in 0..<12 { _ = try await bench.cache.bytes(ref, at: Int64(part * chunk), upTo: 1, ahead: 0) }
        // The app was closed: a new cache reads the same folder.
        let later = MediaFileCache(folder: bench.folder, limit: 1 << 30, session: MediaServerStub.session(), client: DaemonClient(), pause: { _ in })
        MediaServerStub.with(bench.host) { $0.asked = [] }
        #expect(try Data(contentsOf: try await later.file(ref)) == data)
        #expect(bench.asked.allSatisfy { !$0.hasPrefix("bytes=0-") })
        let sum = bench.asked.reduce(0) { sum, r in
            let e = r.dropFirst(6).split(separator: "-").compactMap { Int($0) }
            return sum + e[1] - e[0] + 1
        }
        #expect(sum == chunk * 28)
    }

    @Test func aServerWithoutRangesStillWorks() async throws {
        let bench = MediaBench()
        let data = bytes(chunk * 2 + 5)
        let ref = bench.file("ba", data)
        MediaServerStub.with(bench.host) { $0.ignoresRanges = true }
        #expect(try await bench.cache.bytes(ref, at: Int64(chunk + 1), upTo: 4, ahead: 0) == data.subdata(in: (chunk + 1)..<(chunk + 5)))
        _ = try await bench.cache.bytes(ref, at: 0, upTo: 4, ahead: 0)
        #expect(bench.asked.count == 1)
    }

    @Test func aSizeTheItemDoesNotSayIsAsked() async throws {
        let bench = MediaBench()
        let data = bytes(chunk + 9)
        let ref = bench.file("bb", data, size: 0)
        #expect(try await bench.cache.size(ref) == Int64(data.count))
        #expect(try await bench.cache.bytes(ref, at: Int64(chunk), upTo: 100, ahead: 0) == data.suffix(9))
    }

    @Test func twoReadersShareOneRequest() async throws {
        let bench = MediaBench()
        let data = bytes(chunk)
        let ref = bench.file("bc", data)
        MediaServerStub.with(bench.host) { $0.delay = 0.05 }
        try await withThrowingTaskGroup(of: Data.self) { group in
            for i in 0..<6 { group.addTask { try await bench.cache.bytes(ref, at: Int64(i), upTo: 1, ahead: 0) } }
            var n = 0
            for try await d in group { n += d.count }
            #expect(n == 6)
        }
        #expect(bench.asked.count == 1)
    }

    /// The host moved from the local network to the remote connection.
    @Test func theNewAddressOfAHostIsAskedAtOnce() async throws {
        let bench = MediaBench()
        let data = bytes(100), old = bench.file("bd", data), moved = "\(bench.host)b"
        MediaServerStub.with(bench.host) { $0.delay = 60 }
        let lost = Task { try await bench.cache.bytes(old, at: 0, upTo: 10, ahead: 0) }
        try await until("the old address is asked") { bench.asked.count == 1 }
        MediaServerStub.with(moved) { $0.files["bd"] = data }
        let new = MediaFileRef(baseURL: URL(string: "http://\(moved)")!, hash: "bd", filename: old.filename, mime: old.mime, size: old.size)
        let read = Task { try await bench.cache.bytes(new, at: 0, upTo: 10, ahead: 0) }
        try await until("the new address is asked") { MediaServerStub.with(moved) { $0.asked.count } == 1 }
        MediaServerStub.with(bench.host) { $0.delay = 0 }
        #expect(try await read.value == data.prefix(10))
        #expect(try await lost.value == data.prefix(10))
    }

    /// The pictures of a chat ask for their files far ahead.
    @Test func wholeFilesLeaveRoomForAPlayer() async throws {
        let bench = MediaBench()
        let pictures = (0..<8).map { bench.file("e\($0)", bytes(100, seed: $0)) }, film = bench.file("ef", bytes(chunk))
        MediaServerStub.with(bench.host) { $0.delay = 60 }
        let files = pictures.map { ref in Task { try await bench.cache.file(ref) } }
        try await until("the first files are asked") { bench.asked.count == MediaFileCache.allLanes }
        try await Task.sleep(for: .milliseconds(200))
        #expect(bench.asked.count == MediaFileCache.allLanes)
        let read = Task { try await bench.cache.bytes(film, at: 0, upTo: 10, ahead: 0) }
        try await until("the player is served") { bench.asked.count == MediaFileCache.allLanes + 1 }
        // One that waits is no longer wanted: it leaves the queue, and the others keep their turn.
        let asked = Set(MediaServerStub.with(bench.host) { $0.asked.map(\.hash) })
        let waits = try #require(pictures.firstIndex { !asked.contains($0.hash) })
        files[waits].cancel()
        await #expect(throws: CancellationError.self) { _ = try await files[waits].value }
        MediaServerStub.with(bench.host) { $0.delay = 0 }
        for (i, file) in files.enumerated() where i != waits { #expect(try Data(contentsOf: try await file.value) == bytes(100, seed: i)) }
        #expect(try await read.value.count == 10)
        #expect(bench.asked.count == pictures.count)
    }

    @Test func theWholeFilesOfASilentHostHoldBackNoOther() async throws {
        let bench = MediaBench(), other = "\(bench.host)b", data = bytes(100, seed: 9)
        let lost = (0..<(MediaFileCache.allLanes + 2)).map { bench.file("e\($0)", bytes(100, seed: $0)) }
        MediaServerStub.with(bench.host) { $0.delay = 60 }
        let files = lost.map { ref in Task { try await bench.cache.file(ref) } }
        try await until("the silent host is asked") { bench.asked.count == MediaFileCache.allLanes }
        MediaServerStub.with(other) { $0.files["ef"] = data }
        let ref = MediaFileRef(baseURL: URL(string: "http://\(other)")!, hash: "ef", filename: "x.png", mime: "image/png", size: 100)
        let file = Task { try await bench.cache.file(ref) }
        try await until("the other host is asked") { MediaServerStub.with(other) { $0.asked.count } == 1 }
        MediaServerStub.with(bench.host) { $0.delay = 0 }
        #expect(try Data(contentsOf: try await file.value) == data)
        for (i, file) in files.enumerated() { #expect(try Data(contentsOf: try await file.value) == bytes(100, seed: i)) }
        #expect(bench.asked.count == lost.count)
    }

    /// A picture seen again stays longer than one seen before it.
    @Test func aFileOpenedAgainIsTheLastOneToLeave() async throws {
        let bench = MediaBench(limit: Int64(chunk * 5 / 2))
        let refs = (0..<2).map { bench.file("d\($0)", bytes(chunk, seed: $0)) }
        for (i, ref) in refs.enumerated() {
            _ = try await bench.cache.file(ref)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(i) * 60 - 3_600)],
                                                  ofItemAtPath: bench.folder.appendingPathComponent(ref.hash).path)
        }
        _ = try await bench.cache.file(refs[0])
        _ = try await bench.cache.file(bench.file("d2", bytes(chunk, seed: 2)))
        await bench.cache.trim(keeping: "d2")
        #expect(refs.map { bench.cache.ready($0) != nil } == [true, false])
    }

    /// The person clears the caches of the app, before the download goes on or in the middle of it.
    @Test func aFolderThatWasEmptiedNeverLeavesAHole() async throws {
        let bench = MediaBench()
        let data = bytes(chunk * 40 + 9), first = bench.file("fa", data), second = bench.file("fb", data)
        _ = try await bench.cache.bytes(first, at: 0, upTo: 10, ahead: 3)
        try await until("the first parts") { await bench.cache.kept(first) == chunk * 4 }
        try FileManager.default.removeItem(at: bench.folder)
        #expect(try Data(contentsOf: try await bench.cache.file(first)) == data)

        MediaServerStub.with(bench.host) { $0.delay = 0.2 }
        let file = Task { try await bench.cache.file(second) }
        try await until("some parts") { await bench.cache.kept(second) > 0 }
        try await Task.sleep(for: .milliseconds(50))
        try FileManager.default.removeItem(at: bench.folder)
        #expect(try Data(contentsOf: try await file.value) == data)
    }

    @Test func aFileOnItsWayIsNeverDeleted() async throws {
        let bench = MediaBench(limit: Int64(chunk * 4))
        let first = bench.file("ga", bytes(chunk * 24, seed: 1)), second = bench.file("gb", bytes(chunk * 24, seed: 2))
        MediaServerStub.with(bench.host) { $0.delay = 0.05 }
        async let one = bench.cache.file(first)
        async let two = bench.cache.file(second)
        _ = try await (one, two)
        #expect(bench.asked.count == 6) // no part was asked twice
        #expect([first, second].contains { bench.cache.ready($0) != nil })
    }

    private func until(_ what: Comment, _ done: () async -> Bool) async throws {
        var patience = MediaPatience()
        repeat {
            if await done() { return }
        } while try await patience.more()
        Issue.record(what)
    }

    @Test func theOldestFilesLeaveWhenTheFolderIsFull() async throws {
        let bench = MediaBench()
        var refs: [MediaFileRef] = []
        for i in 0..<4 { refs.append(bench.file("c\(i)", bytes(chunk, seed: i))) }
        for (i, ref) in refs.enumerated() {
            _ = try await bench.cache.file(ref)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(i) * 60 - 3_600)],
                                                  ofItemAtPath: bench.folder.appendingPathComponent(ref.hash).path)
        }
        let small = MediaFileCache(folder: bench.folder, limit: Int64(chunk * 5 / 2), session: MediaServerStub.session(), client: DaemonClient())
        await small.trim(keeping: refs[0].hash)
        // The first one is in use; the next oldest ones left.
        #expect(refs.map { small.ready($0) != nil } == [true, false, false, true])
    }

    @Test func aNameWithoutTheRightExtensionGetsOne() {
        func name(_ filename: String, _ mime: String) -> String {
            MediaFileRef(baseURL: URL(string: "http://h")!, hash: "a", filename: filename, mime: mime, size: 1).name
        }
        #expect(name("clip", "video/mp4") == "clip.mp4")
        #expect(name("clip.txt", "video/quicktime") == "clip.mov")
        #expect(name("note.m4a", "audio/mp4") == "note.m4a")
        #expect(name("shot.png", "image/png") == "shot.png")
        #expect(name("v1.2 draft", "image/jpeg") == "v1.2 draft.jpeg")
    }
}

private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func add(_ v: Double) { lock.withLock { values.append(v) } }
    var all: [Double] { lock.withLock { values } }
}
