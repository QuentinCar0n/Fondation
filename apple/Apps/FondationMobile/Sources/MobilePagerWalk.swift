#if DEBUG
import SwiftUI
import UIKit

// Debug only, never in Release. The slide between the new chat and the full list, walked by the app
// itself: `-FONDATION_NAV_LOOP <rounds> -FONDATION_NAV_STEPS pager`. Each round: open by tap, close by
// tap, open and close with a finger (one move per frame, through the pager's own gesture code), close
// with the pencil (the composer takes the keyboard) and open again over that keyboard.
// Documents/pager-walk.json holds one entry per slide:
//   tap_ms          from the tap (or the finger's lift) to the first frame where the list has moved
//   frames, dropped, longest_ms   of the main thread, from the tap to 600 ms after it
//   main_ms         processor time of the main thread in that window (barely moved by a loaded Mac)
//   bodies          view bodies evaluated in that window, by name (MobilePagerWalk.body)
@MainActor
final class MobilePagerWalk: NSObject {
    static let shared = MobilePagerWalk()
    static var asked: Bool { UserDefaults.standard.string(forKey: "FONDATION_NAV_STEPS") == "pager" }

    enum Finger { case move(open: Bool, x: CGFloat), lift(open: Bool, x: CGFloat, predicted: CGFloat) }

    /// Set by the pager: the finger of the walk goes through the pager's gesture code.
    var finger: ((Finger) -> Void)?
    /// Set by the pager: a view of the list page, read to know where the page is drawn, frame after frame.
    var page: (() -> UIView?)?
    private var mark: UIView? { page?() }

    private struct Slide {
        var label: String
        var startX: CGFloat
        var start: CFTimeInterval
        var firstMove: CFTimeInterval?
        var frames: [Double] = []
        var still = 0
        var cpu: Double
        var bodies: [String: Int] = [:]
    }
    private var slide: Slide?
    private var slides: [[String: Any]] = []
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var lastX: CGFloat = 0
    private var fingerPath: (open: Bool, start: CFTimeInterval)?

    static func body(_ name: String) { shared.slide?.bodies[name, default: 0] += 1 }

    private static func mainThreadMs() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000 }

    /// Left edge of the list page in the window, as drawn now.
    private var x: CGFloat {
        guard let mark, let window = mark.window else { return 0 }
        let layer = mark.layer.presentation() ?? mark.layer
        return layer.convert(CGPoint.zero, to: window.layer.presentation() ?? window.layer).x
    }

    func run(rounds: Int, open: @escaping () -> Void, close: @escaping () -> Void, pencil: @escaping () -> Void) async {
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        let probe = MobileFrameProbe.shared
        probe.startLoop()
        func step(_ label: String, _ seconds: Double, _ change: () -> Void) async {
            begin(label)
            probe.mark(label)
            change()
            try? await Task.sleep(for: .seconds(seconds))
            probe.mark(nil)
            end()
            try? await Task.sleep(for: .milliseconds(900))
        }
        for _ in 0..<rounds {
            await step("home>list", 0.6, open)
            await step("list>home", 0.6, close)
            await step("home>list finger", 1.1) { fingerPath = (true, CACurrentMediaTime()) }
            await step("list>home finger", 1.1) { fingerPath = (false, CACurrentMediaTime()) }
            await step("home>list again", 0.6, open)
            await step("list>home pencil", 0.6, pencil)
            await step("home>list keyboard", 0.6, open)
            await step("list>home last", 0.6, close)
        }
        link?.invalidate()
        link = nil
        probe.finishLoop()
        write()
    }

    private func begin(_ label: String) {
        lastX = x
        slide = Slide(label: label, startX: lastX, start: CACurrentMediaTime(), cpu: Self.mainThreadMs())
        last = 0
    }

    private func end() {
        guard let s = slide else { return }
        slide = nil
        let budget = 1000.0 / Double(max(UIScreen.main.maximumFramesPerSecond, 1))
        slides.append([
            "label": s.label,
            "tap_ms": s.firstMove.map { ($0 - s.start) * 1000 } ?? -1,
            "frames": s.frames.count,
            "dropped": s.frames.reduce(0) { $0 + max(0, Int(($1 / budget).rounded()) - 1) },
            "longest_ms": s.frames.max() ?? 0,
            "still": s.still,
            "main_ms": Self.mainThreadMs() - s.cpu,
            "bodies": s.bodies,
            "end_x": x,
        ])
    }

    @objc private func tick(_ l: CADisplayLink) {
        moveFinger()
        guard slide != nil else { return }
        let now = x
        if last > 0 { slide?.frames.append((l.timestamp - last) * 1000) } else if let start = slide?.start, l.timestamp > start {
            slide?.frames.append((l.timestamp - start) * 1000)
        }
        last = l.timestamp
        if slide?.firstMove == nil {
            if abs(now - (slide?.startX ?? 0)) > 0.5 { slide?.firstMove = CACurrentMediaTime() }
        } else if now == lastX, abs(now - (slide?.startX ?? 0)) < (mark?.window?.bounds.width ?? 0) - 1 {
            slide?.still += 1
        }
        lastX = now
    }

    /// 0.45 s across 80 % of the page, one move per frame, then the finger lifts.
    private func moveFinger() {
        guard let p = fingerPath, let width = mark?.window?.bounds.width else { return }
        let t = min(1, (CACurrentMediaTime() - p.start) / 0.45)
        let far = width * 0.8 * CGFloat(t * t * (3 - 2 * t))
        let moved = max(1, far) * (p.open ? 1 : -1)
        if t < 1 { finger?(.move(open: p.open, x: moved)) } else {
            fingerPath = nil
            finger?(.lift(open: p.open, x: moved, predicted: moved))
        }
    }

    private func write() {
        let report: [String: Any] = ["max_fps": UIScreen.main.maximumFramesPerSecond, "slides": slides]
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted]) else { return }
        try? data.write(to: dir.appendingPathComponent("pager-walk.json"))
    }
}
#endif
