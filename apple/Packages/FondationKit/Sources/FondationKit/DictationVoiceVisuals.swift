import SwiftUI

/// Visuels de la dictée du composer, partagés par le Mac et l'iOS.
///
/// Repos : l'app affiche son propre glyphe `mic`. Pendant la dictée, le bouton devient une pastille :
/// - écoute : niveau-mètre qui défile de droite à gauche (barres fines arrondies), chaque barre au vrai
///   niveau du micro quand il a été capté, avec un halo doux à l'accent du thème ;
/// - préparation : barres à plat qui respirent ;
/// - pause (appel, Siri, bouton Pause) : barres à plat, immobiles ;
/// - transcription : trois points qui ondulent pendant que le dernier segment se termine.
///
/// Performance : les niveaux sont lus par une fermeture DANS le `TimelineView` (via `Canvas`). Le corps
/// du bouton et le composer ne sont pas redessinés à chaque échantillon. « Réduire les animations » : une
/// forme fixe à la hauteur de la voix, relue deux à trois fois par seconde, rien ne défile.
public enum DictationVoiceState: Equatable, Sendable {
    case idle, preparing, listening, paused, transcribing

    /// Valeur VoiceOver de la pastille.
    public var accessibilityValue: String {
        switch self {
        case .idle: ""
        case .preparing: "Preparing voice input"
        case .listening: "Listening"
        case .paused: "Paused"
        case .transcribing: "Transcribing"
        }
    }
}

extension EnvironmentValues {
    /// Force le rendu statique (preuves) en plus de « Réduire les animations » du système.
    @Entry var dictationStaticRendering = false
}

/// Calcul pur de la forme d'onde (testé dans FondationKitTests).
public enum DictationWaveMath {
    /// Hauteurs (0...1) des barres, en niveau-mètre qui défile (issue #10) : la barre de droite porte le
    /// niveau le plus récent, les autres remontent l'historique vers la gauche, comme Mémos vocaux. Le
    /// silence donne des points à plat, la voix des barres à sa hauteur ; rien ne bouge tout seul. One bar for
    /// each level, whatever the width: with every other level, a loud one showed one time out of two.
    public static func targets(levels: [Float], bars: Int) -> [CGFloat] {
        guard bars > 0 else { return [] }
        return (0..<bars).map { i in
            let idx = levels.count - 1 - (bars - 1 - i)
            let raw = idx >= 0 && idx < levels.count ? CGFloat(max(0, min(1, levels[idx]))) : 0
            // Courbe perceptive : les voix douces restent visibles.
            return min(1, pow(raw, 0.7))
        }
    }

    /// Reduce Motion: the same small shape at the height of the voice. Flat in silence, nothing scrolls.
    public static func still(levels: [Float], bars: Int) -> [CGFloat] {
        let height = energy(levels: levels), middle = CGFloat(bars - 1) / 2
        return (0..<max(0, bars)).map { i in
            height * (1 - (middle > 0 ? 0.6 * abs(CGFloat(i) - middle) / middle : 0))
        }
    }

    /// Énergie globale (0...1) : moyenne des derniers niveaux, pour le halo.
    public static func energy(levels: [Float], window: Int = 4) -> CGFloat {
        let recent = levels.suffix(window)
        guard !recent.isEmpty else { return 0 }
        let avg = CGFloat(recent.reduce(0, +)) / CGFloat(recent.count)
        return min(1, pow(max(0, avg), 0.7))
    }

    /// Lissage exponentiel indépendant de la cadence : attaque rapide, relâche plus douce.
    public static func smooth(_ current: CGFloat, toward target: CGFloat, dt: CGFloat,
                              attack: CGFloat = 28, release: CGFloat = 9) -> CGFloat {
        let rate = target > current ? attack : release
        let k = 1 - exp(-rate * max(0, min(dt, 0.1)))
        return current + (target - current) * k
    }
}

/// État lissé, gardé hors observation : le muter pendant le rendu ne relance pas de mise à jour.
@MainActor
final class DictationWaveSmoother {
    var bars: [CGFloat] = []
    var energy: CGFloat = 0
    private var last: Date?

    func step(levels: [Float], bars count: Int, now: Date) {
        let targets = DictationWaveMath.targets(levels: levels, bars: count)
        guard let last else {
            // Première image : calée sur le niveau réel, pas de montée depuis zéro.
            self.last = now
            bars = targets
            energy = DictationWaveMath.energy(levels: levels)
            return
        }
        let dt = CGFloat(now.timeIntervalSince(last))
        self.last = now
        // Chaque barre est un échantillon qui défile vers la gauche : dessinée telle que captée, sans lissage.
        bars = targets
        energy = DictationWaveMath.smooth(energy, toward: DictationWaveMath.energy(levels: levels), dt: dt, attack: 14, release: 5)
    }
}

/// Contenu animé de la pastille (onde, respiration ou points), dessiné dans un `Canvas`.
public struct DictationVoiceGlyph: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dictationStaticRendering) private var staticRendering
    private let state: DictationVoiceState
    private let levels: () -> [Float]
    private let tint: Color
    private let bars: Int
    private let barWidth: CGFloat
    private let spacing: CGFloat
    private let maxHeight: CGFloat
    @State private var smoother = DictationWaveSmoother()

    /// `levels` est appelée à chaque image : passer une fermeture qui lit la session, pas un tableau.
    public init(state: DictationVoiceState, levels: @escaping () -> [Float], tint: Color,
                bars: Int = 7, barWidth: CGFloat = 2.5, spacing: CGFloat = 2.5, maxHeight: CGFloat = 16) {
        self.state = state
        self.levels = levels
        self.tint = tint
        self.bars = bars
        self.barWidth = barWidth
        self.spacing = spacing
        self.maxHeight = maxHeight
    }

    private var width: CGFloat { CGFloat(bars) * barWidth + CGFloat(bars - 1) * spacing }

    public var body: some View {
        Group {
            if state == .listening, reduceMotion, !staticRendering {
                TimelineView(.periodic(from: .now, by: 0.4)) { _ in
                    let values = DictationWaveMath.still(levels: levels(), bars: bars)
                    Canvas { gc, size in draw(&gc, size: size, t: 0, values: values, animated: false) }
                }
            } else if reduceMotion || staticRendering || state == .idle || state == .paused {
                let values = state == .listening ? DictationWaveMath.still(levels: levels(), bars: bars) : []
                Canvas { gc, size in draw(&gc, size: size, t: 0, values: values, animated: false) }
            } else {
                TimelineView(.animation) { ctx in
                    let now = ctx.date
                    let t = now.timeIntervalSinceReferenceDate
                    let lv = state == .listening ? levels() : []
                    let _ = smoother.step(levels: lv, bars: bars, now: now)
                    let values = smoother.bars
                    Canvas { gc, size in draw(&gc, size: size, t: t, values: values, animated: true) }
                }
            }
        }
        .frame(width: width, height: maxHeight)
        .accessibilityHidden(true)
    }

    private func draw(_ gc: inout GraphicsContext, size: CGSize, t: Double, values: [CGFloat], animated: Bool) {
        let minH = barWidth
        let midY = size.height / 2
        switch state {
        case .transcribing:
            // Trois points qui ondulent (dernier segment en cours).
            let d: CGFloat = max(3, barWidth + 1)
            let gap: CGFloat = d * 1.1
            let total = 3 * d + 2 * gap
            let x0 = (size.width - total) / 2
            for i in 0..<3 {
                let phase = animated ? (t * 2.4 - Double(i) * 0.22).truncatingRemainder(dividingBy: 1) : 0.5
                let bump = animated ? pow(max(0, sin(phase * .pi)), 2) : 0.6
                let y = midY - CGFloat(bump) * 2.5
                let r = CGRect(x: x0 + CGFloat(i) * (d + gap), y: y - d / 2, width: d, height: d)
                gc.fill(Path(ellipseIn: r), with: .color(tint.opacity(0.35 + 0.65 * bump)))
            }
        case .idle, .preparing, .listening, .paused:
            let breathing = state == .preparing && animated ? 0.45 + 0.4 * (0.5 + 0.5 * sin(t * 3.2)) : 1
            for i in 0..<bars {
                let v = i < values.count ? values[i] : 0
                // Seul le micro fait bouger les barres : silence = points à plat, aucune boucle factice (issue #10).
                let h = state == .listening ? minH + (size.height - minH) * min(1, v) : minH
                let x = CGFloat(i) * (barWidth + spacing)
                let r = CGRect(x: x, y: midY - h / 2, width: barWidth, height: h)
                let alpha = state == .listening ? 0.7 + 0.3 * min(1, v * 1.5) : 1
                gc.fill(Path(roundedRect: r, cornerRadius: barWidth / 2), with: .color(tint.opacity(alpha * breathing)))
            }
        }
    }
}

/// Fond de la pastille : halo doux à l'accent du thème qui respire avec l'énergie de la voix.
/// À poser en `.background` derrière la pastille (déborde de `glow` points).
public struct DictationVoiceHalo: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dictationStaticRendering) private var staticRendering
    private let state: DictationVoiceState
    private let levels: () -> [Float]
    private let tint: Color
    private let glow: CGFloat
    @State private var smoother = DictationWaveSmoother()

    public init(state: DictationVoiceState, levels: @escaping () -> [Float], tint: Color, glow: CGFloat = 8) {
        self.state = state
        self.levels = levels
        self.tint = tint
        self.glow = glow
    }

    public var body: some View {
        Group {
            if reduceMotion || staticRendering || state != .listening {
                Canvas { gc, size in draw(&gc, size: size, energy: state == .listening ? 0.3 : 0.12) }
            } else {
                TimelineView(.animation) { ctx in
                    let _ = smoother.step(levels: levels(), bars: 0, now: ctx.date)
                    let e = smoother.energy
                    Canvas { gc, size in draw(&gc, size: size, energy: e) }
                }
            }
        }
        .padding(-glow)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func draw(_ gc: inout GraphicsContext, size: CGSize, energy: CGFloat) {
        let inner = CGRect(origin: .zero, size: size).insetBy(dx: glow, dy: glow)
        let radius = inner.height / 2
        // Halo flouté qui grandit avec la voix.
        var g = gc
        g.addFilter(.blur(radius: 3 + 4 * energy))
        let spread = 1 + 3 * energy
        g.fill(Path(roundedRect: inner.insetBy(dx: -spread, dy: -spread), cornerRadius: radius + spread),
               with: .color(tint.opacity(0.10 + 0.28 * energy)))
        // Teinte et liseré de la pastille.
        let pill = Path(roundedRect: inner, cornerRadius: radius)
        gc.fill(pill, with: .color(tint.opacity(0.07 + 0.06 * energy)))
        gc.stroke(Path(roundedRect: inner.insetBy(dx: 0.5, dy: 0.5), cornerRadius: radius - 0.5),
                  with: .color(tint.opacity(0.22 + 0.25 * energy)), lineWidth: 1)
    }
}

/// Fond complet de la pastille : verre Liquid Glass (macOS 26 / iOS 26, sans effet sinon) et halo.
/// À poser dans un `.background { if active { ... } }` : la vue du bouton garde son identité entre repos
/// et écoute, donc le geste « maintenir pour parler » survit à la transition.
public struct DictationPillBackground: View {
    private let state: DictationVoiceState
    private let levels: () -> [Float]
    private let tint: Color

    public init(state: DictationVoiceState, levels: @escaping () -> [Float], tint: Color) {
        self.state = state
        self.levels = levels
        self.tint = tint
    }

    public var body: some View {
        ZStack {
            if #available(macOS 26.0, iOS 26.0, *) {
                Color.clear.glassEffect(.regular.tint(tint.opacity(0.06)), in: Capsule())
            }
            DictationVoiceHalo(state: state, levels: levels, tint: tint)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Ressort commun repos vers écoute et retour.
public extension Animation {
    static var dictationMorph: Animation { .spring(response: 0.34, dampingFraction: 0.82) }
    /// Reduce Motion: a short fade, nothing grows. The parts then use a plain `.opacity` transition.
    static func dictationMorph(reduceMotion: Bool) -> Animation { reduceMotion ? .easeOut(duration: 0.15) : .dictationMorph }
}
