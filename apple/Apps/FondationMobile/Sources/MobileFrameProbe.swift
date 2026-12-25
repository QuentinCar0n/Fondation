import QuartzCore
import UIKit

/// Sonde de mesure (perf.md) : activée seulement par -FONDATION_FRAME_PROBE <secondes>.
/// Compte les images et les accrocs (intervalle > 1,5 × la période attendue) pendant la fenêtre,
/// puis écrit Documents/frame-probe.json. Aucun coût quand la clé est absente.
@MainActor
final class MobileFrameProbe: NSObject {
    static let shared = MobileFrameProbe()
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var durations: [Double] = []
    private var hitchMs: Double = 0
    private var started: CFTimeInterval = 0

    func startIfRequested() {
        #if !DEBUG
        return // Test probe: never in a Release build (audit OPS3).
        #endif
        let secs = UserDefaults.standard.double(forKey: "FONDATION_FRAME_PROBE")
        guard secs > 0, link == nil else { return }
        // Avec -FONDATION_PRELOAD_EARLIER, la sonde démarre après le chargement de l'historique (MobileTimelineMetrics).
        if MobileTimelineMetrics.preloadTarget > 0 && !MobileTimelineMetrics.preloadDone { return }
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        started = CACurrentMediaTime()
        DispatchQueue.main.asyncAfter(deadline: .now() + secs) { [weak self] in self?.finish() }
    }

    // -FONDATION_AUTOSCROLL 1 : défilement aller-retour piloté par l'app elle-même (aucun outil d'automatisation
    // sur le thread principal), pour mesurer la durée d'image du fil seul. Démarre 1 s avant la fenêtre de mesure,
    // sur le plus grand UIScrollView vertical de la fenêtre (fil SwiftUI ou UIKit), en partant de la fin :
    // aller-retour de 2 400 pt en 2,4 s par défaut (pointe d'environ 3 100 pt/s, un lancer rapide).
    private weak var autoScroll: UIScrollView?
    private var autoBase: CGFloat = 0
    private var autoStart: CFTimeInterval = 0
    private var autoClass = ""

    private func driveAutoScroll(_ now: CFTimeInterval, skip: Double) {
        guard UserDefaults.standard.double(forKey: "FONDATION_AUTOSCROLL") > 0, now - started > skip - 1 else { return }
        if autoScroll == nil {
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            var best: UIScrollView?
            var stack: [UIView] = windows
            while let v = stack.popLast() {
                if let sv = v as? UIScrollView, !(sv is UITextView), !v.isHidden, v.window != nil,
                   sv.bounds.height > 300, sv.contentSize.height > sv.bounds.height + 1000,
                   sv.contentSize.height > (best?.contentSize.height ?? 0) { best = sv }
                stack.append(contentsOf: v.subviews)
            }
            guard let sv = best else { return }
            autoClass = String(describing: type(of: sv))
            autoScroll = sv
            autoBase = sv.contentSize.height + sv.adjustedContentInset.bottom - sv.bounds.height
            autoStart = now
        }
        guard let sv = autoScroll else { return }
        let t = now - autoStart
        // -FONDATION_AUTOSCROLL <amplitude en pt> (1 = 2 400 pt) ; la période grandit avec l'amplitude (1 s par 1 000 pt).
        let v = UserDefaults.standard.double(forKey: "FONDATION_AUTOSCROLL")
        let amp = v > 1 ? v : 2400
        let y = autoBase - amp * (1 - cos(2 * .pi * t / (amp / 1000))) / 2
        sv.contentOffset.y = max(-sv.adjustedContentInset.top, y)
    }

    // Navigation loop (-FONDATION_NAV_LOOP, MobileNavLoop): frames grouped by the transition that runs.
    private var segment: String?
    private var segments: [String: [Double]] = [:]
    private var segmentHitchMs: [String: Double] = [:]
    private var segmentRuns: [String: Int] = [:]
    private var loopMode = false

    /// Starts the probe for the navigation loop: no timer, `finishLoop()` writes the report.
    func startLoop() {
        #if DEBUG
        guard link == nil else { return }
        loopMode = true
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        started = CACurrentMediaTime()
        #endif
    }

    /// The transition now running (nil between two): its frames count for it alone.
    func mark(_ label: String?) {
        segment = label
        if let label { segmentRuns[label, default: 0] += 1 }
    }

    func finishLoop() { if loopMode { finish() } }

    // First message from the home (issue #26): the step starts at the tap on Send, in the composer itself,
    // and the delay until the chat takes the screen and until its first message shows is kept too.
    private var armed: String?
    private var sentAt: CFTimeInterval = 0
    private var delays: [String: [Double]] = [:]

    /// The next `sendTapped()` starts the transition `label`.
    func arm(_ label: String) { if loopMode { armed = label } }

    func sendTapped() {
        guard let label = armed else { return }
        armed = nil
        sentAt = CACurrentMediaTime()
        mark(label)
    }

    /// `what`: "chat_ms" (the route changes) or "message_ms" (the first bubble is on screen); once per send.
    func reached(_ what: String) {
        guard loopMode, sentAt > 0, (delays[what]?.count ?? 0) < (segmentRuns["home>first message"] ?? 0) else { return }
        delays[what, default: []].append((CACurrentMediaTime() - sentAt) * 1000)
    }

    @objc private func tick(_ l: CADisplayLink) {
        if loopMode {
            if last > 0, let seg = segment {
                let dt = (l.timestamp - last) * 1000
                segments[seg, default: []].append(dt)
                let budget = max((l.targetTimestamp - l.timestamp) * 1000, 1000.0 / 120.0)
                if dt > budget * 1.5 { segmentHitchMs[seg, default: 0] += dt - budget }
            }
            last = l.timestamp
            return
        }
        driveAutoScroll(l.timestamp, skip: UserDefaults.standard.object(forKey: "FONDATION_FRAME_PROBE_SKIP") as? Double ?? 7)
        // Les premières secondes (lancement, chargement du thread) sont exclues : seule la phase de défilement compte.
        let skip = UserDefaults.standard.object(forKey: "FONDATION_FRAME_PROBE_SKIP") as? Double ?? 7
        if last > 0 && l.timestamp - started > skip {
            let dt = (l.timestamp - last) * 1000
            durations.append(dt)
            let expected = (l.targetTimestamp - l.timestamp) * 1000
            let budget = max(expected, 1000.0 / 120.0)
            if dt > budget * 1.5 { hitchMs += dt - budget }
        }
        last = l.timestamp
    }

    private func finish() {
        link?.invalidate(); link = nil
        if loopMode { writeLoopReport(); return }
        let skip = UserDefaults.standard.object(forKey: "FONDATION_FRAME_PROBE_SKIP") as? Double ?? 7
        let total = CACurrentMediaTime() - started - skip
        let sorted = durations.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let hitches = zip(durations, durations.indices).filter { $0.0 > 1000.0 / 60.0 * 1.5 }.count
        let report: [String: Any] = [
            "seconds": total, "frames": durations.count,
            "hitches": hitches, "hitch_ms_per_s": hitchMs / max(total, 0.001),
            "p95_frame_ms": p95, "max_frame_ms": sorted.last ?? 0,
            "autoscroll": autoClass,
        ]
        if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
           let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent("frame-probe.json"))
        }
    }

    /// Documents/frame-probe.json for the navigation loop: one entry per transition, all its runs together.
    /// A hitch is a frame longer than 1.5 times the display's frame budget (8.3 ms at 120 Hz).
    private func writeLoopReport() {
        var transitions: [String: Any] = [:]
        for (label, d) in segments {
            let sorted = d.sorted()
            let seconds = d.reduce(0, +) / 1000
            let budget = 1000.0 / Double(max(UIScreen.main.maximumFramesPerSecond, 1))
            transitions[label] = [
                "runs": segmentRuns[label] ?? 0, "frames": d.count,
                "hitches": d.filter { $0 > budget * 1.5 }.count,
                "hitch_ms": segmentHitchMs[label] ?? 0,
                "hitch_ms_per_s": (segmentHitchMs[label] ?? 0) / max(seconds, 0.001),
                "after_tap": label == "home>first message" ? delays : [:],
                "p95_frame_ms": sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))],
                "max_frame_ms": sorted.last ?? 0,
            ] as [String: Any]
        }
        let report: [String: Any] = [
            "mode": "nav_loop", "seconds": CACurrentMediaTime() - started,
            "max_fps": UIScreen.main.maximumFramesPerSecond, "transitions": transitions,
            "composer_zooms": MobileComposerZoom.alignments, // 0: UIKit never used the composer zoom
        ]
        if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
           let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted]) {
            try? data.write(to: dir.appendingPathComponent("frame-probe.json"))
        }
    }
}
