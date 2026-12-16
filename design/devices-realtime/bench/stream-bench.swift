// Measures live device streams of a Fondation daemon, as the Devices wall uses them.
//
//   xcrun swiftc -O stream-bench.swift -o stream-bench
//   ./stream-bench <port> <seconds> <deviceId>:<fps>:<bitrate>:<scale>[:tile] [...]
//
// One WebSocket per argument (the same device may appear twice: a tile and a focused view).
// For each stream: frames per second received, kilobits per second, and the delay from the
// helper's capture to this process receiving the frame (both read CLOCK_UPTIME_RAW, so the
// figure is exact on the host Mac). Prints one line per stream and a JSON summary.
// BENCH_SWIPE=<n> drags up and down on stream n the whole time, so a still screen animates
// (use it only on a simulator nobody else is using).
import Foundation

func nowUs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000 }

final class Probe: @unchecked Sendable {
    let label: String
    let task: URLSessionWebSocketTask
    var frames = 0, bytes = 0, keys = 0
    var delays: [Double] = []
    var firstFrameMs: Double?
    let opened = nowUs()
    var width = 0, height = 0
    let lock = NSLock()

    init(session: URLSession, url: URL, label: String) {
        self.label = label
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 16 << 20
    }

    func start() { task.resume(); pump() }

    func pump() {
        task.receive { [self] r in
            guard case .success(let m) = r else { return }
            if case .data(let d) = m, let kind = d.first {
                let now = nowUs()
                lock.lock()
                if kind == 1, d.count >= 5 {
                    width = Int(d[1]) << 8 | Int(d[2]); height = Int(d[3]) << 8 | Int(d[4])
                }
                if kind == 2, d.count > 10 {
                    if firstFrameMs == nil { firstFrameMs = Double(now - opened) / 1000 }
                    frames += 1; bytes += d.count
                    if d[1] & 1 == 1 { keys += 1 }
                    var cap: UInt64 = 0
                    for i in 2..<10 { cap = cap << 8 | UInt64(d[i]) }
                    if cap > 0, cap <= now { delays.append(Double(now - cap) / 1000) }
                }
                lock.unlock()
            }
            pump()
        }
    }
}

func pct(_ a: [Double], _ p: Double) -> Double {
    guard !a.isEmpty else { return 0 }
    let s = a.sorted()
    return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
}

let args = CommandLine.arguments
guard args.count >= 4, let port = Int(args[1]), let secs = Double(args[2]) else {
    print("usage: stream-bench <port> <seconds> <deviceId>:<fps>:<bitrate>:<scale> ..."); exit(2)
}
let session = URLSession(configuration: .ephemeral)
var probes: [Probe] = []
for (i, spec) in args.dropFirst(3).enumerated() {
    let p = spec.split(separator: ":").map(String.init)
    let id = p[0]
    let fps = p.count > 1 ? p[1] : "60", br = p.count > 2 ? p[2] : "8000000", sc = p.count > 3 ? p[3] : "0.75"
    let tile = p.count > 4 && p[4] == "tile"
    let url = URL(string: "ws://127.0.0.1:\(port)/api/devices/\(id)/stream?fps=\(fps)&bitrate=\(br)&scale=\(sc)&tile=\(tile ? 1 : 0)")!
    let probe = Probe(session: session, url: url, label: "#\(i) \(id.prefix(8)) \(tile ? "tile" : "focus") fps=\(fps) scale=\(sc)")
    probes.append(probe)
    probe.start()
}
if let n = ProcessInfo.processInfo.environment["BENCH_SWIPE"].flatMap(Int.init), n < probes.count {
    let t = probes[n].task
    func touch(_ phase: String, _ y: Double) {
        t.send(.string(#"{"type":"touch","phase":"\#(phase)","x":0.5,"y":\#(y)}"#)) { _ in }
    }
    Thread.detachNewThread {
        var down = true
        while true {
            let (a, b) = down ? (0.25, 0.75) : (0.75, 0.25)
            touch("down", a)
            for i in 1...20 { Thread.sleep(forTimeInterval: 0.016); touch("move", a + (b - a) * Double(i) / 20) }
            touch("up", b)
            Thread.sleep(forTimeInterval: 0.35)
            down.toggle()
        }
    }
}
// Warm-up (helper start, first keyframe), then measure.
Thread.sleep(forTimeInterval: 3)
for p in probes { p.lock.lock(); p.frames = 0; p.bytes = 0; p.delays = []; p.keys = 0; p.lock.unlock() }
Thread.sleep(forTimeInterval: secs)
var out: [[String: Any]] = []
for p in probes {
    p.lock.lock()
    let fps = Double(p.frames) / secs, kbps = Double(p.bytes) * 8 / secs / 1000
    print(String(format: "%@  %dx%d  %.1f fps  %.0f kbit/s  delay p50 %.1f ms  p95 %.1f ms  first frame %.0f ms",
                 p.label, p.width, p.height, fps, kbps, pct(p.delays, 0.5), pct(p.delays, 0.95), p.firstFrameMs ?? -1))
    out.append(["stream": p.label, "width": p.width, "height": p.height, "fps": fps, "kbps": kbps,
                "delay_p50_ms": pct(p.delays, 0.5), "delay_p95_ms": pct(p.delays, 0.95), "first_frame_ms": p.firstFrameMs ?? -1])
    p.lock.unlock()
    p.task.cancel(with: .normalClosure, reason: nil)
}
if let d = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) {
    print(String(decoding: d, as: UTF8.self))
}
