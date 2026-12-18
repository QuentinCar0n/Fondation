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

    @objc private func tick(_ l: CADisplayLink) {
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
}
