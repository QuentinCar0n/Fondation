import CoreGraphics
import Foundation
import FondationKit

// Bureau à distance : commandes d'entrée envoyées au démon (spec 5.1 et 5.2, messages texte JSON)
// et machine à états des gestes tactiles (spec 8, modes trackpad et direct). Tout est pur et
// testé : la vue ne fait que fournir les positions des doigts et l'heure.

public enum DesktopButton: String, Sendable, Equatable, CaseIterable {
    case left, right, middle
}

public enum DesktopPointerPhase: String, Sendable, Equatable {
    case move, down, up
}

/// Phase de `scroll` et `gesture`.
public enum DesktopPhase: String, Sendable, Equatable {
    case began, changed, ended, none
}

/// Modificateurs de `key.mods`, dans l'ordre d'envoi.
public enum DesktopModifier: String, Sendable, Equatable, Hashable, CaseIterable {
    case cmd, opt, ctrl, shift, fn
}

/// Commande texte du client vers le démon.
public enum DesktopCommand: Sendable, Equatable {
    /// `x`, `y` de 0 à 1 de l'écran capturé.
    case pointer(phase: DesktopPointerPhase, x: Double, y: Double, button: DesktopButton, clicks: Int?)
    /// Déplacement relatif en points du Mac, boutons tenus.
    case pointerDelta(dx: Double, dy: Double, buttons: [DesktopButton])
    /// Défilement en pixels ; `dy` positif fait descendre le contenu (défilement naturel).
    case scroll(dx: Double, dy: Double, phase: DesktopPhase)
    /// Code de touche virtuelle macOS (0 à 127).
    case key(code: UInt16, down: Bool, mods: Set<DesktopModifier>)
    case text(String)
    case gesture(kind: String, value: Double, phase: DesktopPhase)
    /// Remplace le presse-papiers du Mac.
    case clipboard(String)
    case keyframe
    case rate(fps: Int, bitrate: Int, scale: Double)
    case display(id: UInt32)
    case ping(t: Double)

    /// Objet JSON du message (clés de la spec 5.1).
    public var jsonObject: [String: Any] {
        switch self {
        case let .pointer(phase, x, y, button, clicks):
            var o: [String: Any] = ["type": "pointer", "phase": phase.rawValue, "x": x, "y": y, "button": button.rawValue]
            if let clicks { o["clicks"] = clicks }
            return o
        case let .pointerDelta(dx, dy, buttons):
            return ["type": "pointer_delta", "dx": dx, "dy": dy, "buttons": buttons.map(\.rawValue)]
        case let .scroll(dx, dy, phase):
            return ["type": "scroll", "dx": dx, "dy": dy, "phase": phase.rawValue]
        case let .key(code, down, mods):
            return ["type": "key", "code": Int(code), "down": down,
                    "mods": DesktopModifier.allCases.filter(mods.contains).map(\.rawValue)]
        case let .text(t):
            return ["type": "text", "text": t]
        case let .gesture(kind, value, phase):
            return ["type": "gesture", "kind": kind, "value": value, "phase": phase.rawValue]
        case let .clipboard(t):
            return ["type": "clipboard", "text": t]
        case .keyframe:
            return ["type": "keyframe"]
        case let .rate(fps, bitrate, scale):
            return ["type": "rate", "fps": fps, "bitrate": bitrate, "scale": scale]
        case let .display(id):
            return ["type": "display", "id": Int(id)]
        case let .ping(t):
            return ["type": "ping", "t": t]
        }
    }

    /// Texte JSON envoyé sur le socket (clés triées, stable pour les tests).
    public var jsonString: String? {
        guard let d = try? JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys]) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Commandes qui pilotent le Mac (ignorées par le démon tant que la session n'est pas `live`).
    public var isInput: Bool {
        switch self {
        case .pointer, .pointerDelta, .scroll, .key, .text, .gesture, .clipboard: true
        default: false
        }
    }
}

/// Qualité choisie dans la barre d'outils (`rate`).
public enum DesktopQuality: String, Sendable, CaseIterable, Identifiable {
    case smooth, balanced, saver
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .smooth: "Smooth (60 fps)"
        case .balanced: "Balanced (30 fps)"
        case .saver: "Data saver (15 fps)"
        }
    }

    public var command: DesktopCommand {
        switch self {
        case .smooth: .rate(fps: 60, bitrate: 12_000_000, scale: 1)
        case .balanced: .rate(fps: 30, bitrate: 4_000_000, scale: 0.6)
        case .saver: .rate(fps: 15, bitrate: 1_500_000, scale: 0.5)
        }
    }
}

/// Accélération du pointeur en mode trackpad : un geste lent reste précis, un geste rapide
/// traverse l'écran du Mac (bien plus grand que celui du téléphone).
public enum DesktopPointerAcceleration {
    /// Gain de base (points du Mac par point du téléphone, geste lent).
    public static let baseGain = 1.6
    /// Vitesse (pt/s) sous laquelle le gain reste celui de base.
    public static let threshold = 150.0
    /// Gain maximal (geste très rapide).
    public static let maxGain = 4.8

    /// Gain pour une vitesse de doigt en points par seconde. Croissant, borné.
    public static func gain(speed: Double) -> Double {
        guard speed.isFinite, speed > threshold else { return baseGain }
        return min(maxGain, baseGain * (1 + (speed - threshold) / 500))
    }

    /// Déplacement du doigt (points) pendant `dt` secondes, en déplacement du pointeur (points du Mac).
    public static func apply(dx: Double, dy: Double, dt: Double) -> (dx: Double, dy: Double) {
        let speed = (dx * dx + dy * dy).squareRoot() / max(dt, 1.0 / 240)
        let g = gain(speed: speed)
        return (dx * g, dy * g)
    }
}

/// Machine à états des gestes sur la vue du bureau.
///
/// Trackpad (par défaut) : un doigt qui glisse déplace le pointeur (`pointer_delta`, accéléré),
/// un toucher clique, deux touchers double cliquent, toucher puis glisser fait un glisser,
/// deux doigts touchés font un clic droit, deux doigts qui glissent font défiler.
/// Direct : le doigt est le pointeur (`pointer` en coordonnées absolues) ; deux doigts gardent
/// le défilement et le clic droit.
/// Dans les deux modes, deux doigts qui s'écartent ou se rapprochent zooment la vue en local
/// (aucun événement envoyé), et leur centre déplace la vue.
///
/// En mode trackpad, la machine tient une estimation du pointeur du Mac (`cursor`, de 0 à 1)
/// qui suit les mêmes bornes que le helper. Le helper envoie la vraie position (kind 4) :
/// `remoteCursor` la reprend quand aucun doigt n'est posé. Sans elle, le premier contact
/// recale le pointeur une fois (`pointer move`) pour que les clics tombent là où on les voit.
public struct DesktopTouchMachine {
    public enum Mode: String, Sendable, CaseIterable, Identifiable {
        case trackpad, direct
        public var id: String { rawValue }
    }

    public enum Output: Sendable, Equatable {
        case send(DesktopCommand)
        /// Zoom local : facteur relatif autour d'un point de la vue.
        case zoom(scale: Double, anchor: CGPoint)
        /// Déplacement local de la vue, en points.
        case pan(dx: Double, dy: Double)
        /// Nouvelle position estimée du pointeur (0 à 1), pour que la vue zoomée le suive.
        case cursor(CGPoint)
    }

    public struct Tuning: Sendable {
        public var tapMaxDuration: TimeInterval = 0.3
        public var tapSlop: Double = 10
        public var doubleTapWindow: TimeInterval = 0.28
        public var multiClickWindow: TimeInterval = 0.4
        public var pinchRatio: Double = 0.12
        public var holdToPress: TimeInterval = 0.18
        public var scrollGain: Double = 1.5
        public init() {}
    }

    public private(set) var mode: Mode = .trackpad
    /// Position estimée du pointeur du Mac, de 0 à 1.
    public var cursor = CGPoint(x: 0.5, y: 0.5)
    /// Le pointeur du Mac a été placé sur `cursor` (sinon le premier contact le recale).
    public var cursorSynced = false
    /// Taille de l'écran capturé en points (conversion des deltas en fractions).
    public var displaySize = CGSize(width: 1440, height: 900)
    /// Point de la vue vers fraction de la vidéo (mode direct), borné à 0...1.
    public var normalize: @Sendable (CGPoint) -> CGPoint = { $0 }
    public var tuning = Tuning()

    private struct One {
        var start: CGPoint
        var startT: TimeInterval
        var last: CGPoint
        var lastT: TimeInterval
        var moved = false
        /// Trackpad : glisser en cours (bouton gauche tenu).
        var dragging = false
        /// Trackpad : contact arrivé juste après un toucher (double clic ou glisser).
        var second = false
        /// Direct : `down` envoyé.
        var pressed = false
        /// Direct : rang du clic (1 à 3).
        var clicks = 1
    }

    private enum TwoKind { case undecided, scroll, pinch }

    private struct Two {
        var startC: CGPoint
        var startD: Double
        var lastC: CGPoint
        var lastD: Double
        var startT: TimeInterval
        var kind = TwoKind.undecided
        var scrollBegan = false
    }

    private enum Phase {
        case idle
        case one(One)
        case two(Two)
        /// Doigts restants après un geste à deux doigts : ignorés jusqu'au dernier.
        case draining
    }

    private var phase = Phase.idle
    /// Dernier appel à `touches`, pour ne pas reprendre une position du Mac encore en retard.
    private var lastTouchT: TimeInterval = -.infinity
    /// Délai après le dernier contact avant d'accepter la position envoyée par le Mac.
    public static let remoteSettle: TimeInterval = 0.35
    /// Trackpad : toucher en attente (devient un clic, ou le début d'un double clic ou d'un glisser).
    private var pendingTap: (t: TimeInterval, p: CGPoint)?
    /// Direct : dernier relâchement, pour compter les clics multiples.
    private var lastDirectUp: (t: TimeInterval, p: CGPoint, clicks: Int)?

    public init(mode: Mode = .trackpad) { self.mode = mode }

    /// Heure à laquelle appeler `tick` (clic en attente, appui long en mode direct).
    public var deadline: TimeInterval? {
        switch phase {
        case .idle: return pendingTap.map { $0.t + tuning.doubleTapWindow }
        case .one(let o) where mode == .direct && !o.pressed: return o.startT + tuning.holdToPress
        default: return nil
        }
    }

    /// Change de mode : tout geste en cours est abandonné (boutons relâchés).
    public mutating func setMode(_ m: Mode) -> [Output] {
        guard m != mode else { return [] }
        let out = cancel()
        mode = m
        return out
    }

    /// Le pointeur du Mac a été placé ailleurs (survol d'un trackpad d'iPad, changement d'écran).
    public mutating func pointerPlaced(at p: CGPoint) {
        cursor = Self.clamp(p)
        cursorSynced = true
    }

    /// Position réelle du pointeur envoyée par le Mac (kind 4). Reprise seulement au repos
    /// (aucun doigt, aucun toucher en attente, dernier contact plus vieux que `remoteSettle`) :
    /// pendant un geste, l'estimation locale reste la référence. `true` si reprise.
    @discardableResult
    public mutating func remoteCursor(_ p: CGPoint, at t: TimeInterval) -> Bool {
        guard case .idle = phase, pendingTap == nil, t - lastTouchT >= Self.remoteSettle else { return false }
        cursor = Self.clamp(p)
        cursorSynced = true
        return true
    }

    /// Abandon du geste en cours (touches annulées, vue fermée).
    public mutating func cancel() -> [Output] {
        var out: [Output] = []
        switch phase {
        case .one(let o):
            if o.dragging { out += [.send(.pointer(phase: .up, x: cursor.x, y: cursor.y, button: .left, clicks: 1))] }
            if o.pressed {
                let p = normalize(o.last)
                out += [.send(.pointer(phase: .up, x: p.x, y: p.y, button: .left, clicks: o.clicks))]
            }
        case .two(let w):
            if w.kind == .scroll { out += [.send(.scroll(dx: 0, dy: 0, phase: .ended))] }
        default: break
        }
        phase = .idle
        pendingTap = nil
        return out
    }

    /// Positions de tous les doigts posés (ordre d'arrivée), vide quand le dernier se lève.
    public mutating func touches(_ points: [CGPoint], at t: TimeInterval) -> [Output] {
        lastTouchT = t
        let n = points.count
        var out: [Output] = []
        switch phase {
        case .idle:
            if n == 1 {
                out += beginOne(points[0], t)
            } else if n >= 2 {
                out += flushPending()
                phase = .two(Self.two(points, t))
            }
        case .one(var o):
            if n == 0 {
                out += endOne(o, t)
            } else if n == 1 {
                out += moveOne(&o, points[0], t)
                phase = .one(o)
            } else {
                out += abortOne(o)
                phase = .two(Self.two(points, t))
            }
        case .two(var w):
            if n >= 2 {
                out += moveTwo(&w, points)
                phase = .two(w)
            } else {
                out += endTwo(w, t)
                phase = n == 0 ? .idle : .draining
            }
        case .draining:
            if n == 0 { phase = .idle }
        }
        return out
    }

    /// Échéance atteinte : clic simple en attente, ou appui long en mode direct.
    public mutating func tick(at t: TimeInterval) -> [Output] {
        var out: [Output] = []
        switch phase {
        case .idle:
            if let p = pendingTap, t >= p.t + tuning.doubleTapWindow { out += flushPending() }
        case .one(var o):
            if mode == .direct, !o.pressed, t >= o.startT + tuning.holdToPress {
                out += press(&o)
                phase = .one(o)
            }
        default: break
        }
        return out
    }

    // MARK: Un doigt

    private mutating func beginOne(_ p: CGPoint, _ t: TimeInterval) -> [Output] {
        var out: [Output] = []
        var o = One(start: p, startT: t, last: p, lastT: t)
        switch mode {
        case .trackpad:
            if !cursorSynced {
                cursorSynced = true
                out.append(.send(.pointer(phase: .move, x: cursor.x, y: cursor.y, button: .left, clicks: nil)))
            }
            if let pending = pendingTap {
                if t - pending.t <= tuning.doubleTapWindow { o.second = true } else { out += flushPending() }
            }
        case .direct:
            if let l = lastDirectUp, t - l.t <= tuning.multiClickWindow, Self.dist(l.p, p) <= tuning.tapSlop * 3 {
                o.clicks = min(l.clicks + 1, 3)
            }
        }
        phase = .one(o)
        return out
    }

    private mutating func moveOne(_ o: inout One, _ p: CGPoint, _ t: TimeInterval) -> [Output] {
        var out: [Output] = []
        if !o.moved, Self.dist(p, o.start) > tuning.tapSlop { o.moved = true }
        switch mode {
        case .trackpad:
            if o.moved {
                if o.second, !o.dragging {
                    // Toucher puis glisser : bouton gauche tenu jusqu'au relâchement.
                    pendingTap = nil
                    o.dragging = true
                    out.append(.send(.pointer(phase: .down, x: cursor.x, y: cursor.y, button: .left, clicks: 1)))
                }
                let a = DesktopPointerAcceleration.apply(dx: p.x - o.last.x, dy: p.y - o.last.y, dt: t - o.lastT)
                if a.dx != 0 || a.dy != 0 {
                    let w = max(displaySize.width, 1), h = max(displaySize.height, 1)
                    cursor = Self.clamp(CGPoint(x: cursor.x + a.dx / w, y: cursor.y + a.dy / h))
                    out.append(.send(.pointerDelta(dx: a.dx, dy: a.dy, buttons: o.dragging ? [.left] : [])))
                    out.append(.cursor(cursor))
                }
            }
        case .direct:
            if !o.pressed, o.moved { out += press(&o) }
            if o.pressed {
                let n = normalize(p)
                cursor = n
                out.append(.send(.pointer(phase: .move, x: n.x, y: n.y, button: .left, clicks: nil)))
            }
        }
        o.last = p
        o.lastT = t
        return out
    }

    private mutating func endOne(_ o: One, _ t: TimeInterval) -> [Output] {
        var out: [Output] = []
        let isTap = !o.moved && t - o.startT <= tuning.tapMaxDuration
        switch mode {
        case .trackpad:
            if o.dragging {
                out.append(.send(.pointer(phase: .up, x: cursor.x, y: cursor.y, button: .left, clicks: 1)))
            } else if isTap {
                if o.second {
                    pendingTap = nil
                    out += click(cursor, clicks: 1) + click(cursor, clicks: 2)
                } else {
                    pendingTap = (t, o.start)
                }
            } else if o.second {
                // Contact tenu sans bouger après un toucher : le toucher reste un clic.
                out += flushPending()
            }
        case .direct:
            var o = o
            if !o.pressed { out += press(&o) }
            let n = normalize(isTap ? o.start : o.last)
            cursor = n
            out.append(.send(.pointer(phase: .up, x: n.x, y: n.y, button: .left, clicks: o.clicks)))
            lastDirectUp = (t, o.start, o.clicks)
        }
        phase = .idle
        return out
    }

    /// Un deuxième doigt arrive : le geste à un doigt s'arrête proprement.
    private mutating func abortOne(_ o: One) -> [Output] {
        var out: [Output] = []
        if o.dragging { out.append(.send(.pointer(phase: .up, x: cursor.x, y: cursor.y, button: .left, clicks: 1))) }
        if o.second { out += flushPending() }
        if o.pressed {
            let n = normalize(o.last)
            out.append(.send(.pointer(phase: .up, x: n.x, y: n.y, button: .left, clicks: o.clicks)))
        }
        return out
    }

    /// Mode direct : bouton gauche enfoncé au point de départ du doigt.
    private mutating func press(_ o: inout One) -> [Output] {
        o.pressed = true
        let n = normalize(o.start)
        cursor = n
        return [.send(.pointer(phase: .move, x: n.x, y: n.y, button: .left, clicks: nil)),
                .send(.pointer(phase: .down, x: n.x, y: n.y, button: .left, clicks: o.clicks))]
    }

    private mutating func flushPending() -> [Output] {
        guard pendingTap != nil else { return [] }
        pendingTap = nil
        return click(cursor, clicks: 1)
    }

    private func click(_ p: CGPoint, clicks: Int, button: DesktopButton = .left) -> [Output] {
        [.send(.pointer(phase: .down, x: p.x, y: p.y, button: button, clicks: clicks)),
         .send(.pointer(phase: .up, x: p.x, y: p.y, button: button, clicks: clicks))]
    }

    // MARK: Deux doigts

    private static func two(_ pts: [CGPoint], _ t: TimeInterval) -> Two {
        let c = centroid(pts), d = max(spread(pts), 1)
        return Two(startC: c, startD: d, lastC: c, lastD: d, startT: t)
    }

    private mutating func moveTwo(_ w: inout Two, _ pts: [CGPoint]) -> [Output] {
        var out: [Output] = []
        let c = Self.centroid(pts), d = max(Self.spread(pts), 1)
        if w.kind == .undecided {
            if abs(d / w.startD - 1) > tuning.pinchRatio {
                w.kind = .pinch
            } else if Self.dist(c, w.startC) > tuning.tapSlop {
                w.kind = .scroll
            }
        }
        switch w.kind {
        case .pinch:
            out.append(.zoom(scale: d / w.lastD, anchor: c))
            if c != w.lastC { out.append(.pan(dx: c.x - w.lastC.x, dy: c.y - w.lastC.y)) }
        case .scroll:
            let dx = (c.x - w.lastC.x) * tuning.scrollGain, dy = (c.y - w.lastC.y) * tuning.scrollGain
            if !w.scrollBegan {
                w.scrollBegan = true
                out.append(.send(.scroll(dx: dx, dy: dy, phase: .began)))
            } else if dx != 0 || dy != 0 {
                out.append(.send(.scroll(dx: dx, dy: dy, phase: .changed)))
            }
        case .undecided:
            break
        }
        w.lastC = c
        w.lastD = d
        return out
    }

    private mutating func endTwo(_ w: Two, _ t: TimeInterval) -> [Output] {
        switch w.kind {
        case .scroll:
            return [.send(.scroll(dx: 0, dy: 0, phase: .ended))]
        case .undecided where t - w.startT <= tuning.tapMaxDuration:
            // Deux doigts touchés : clic droit (au pointeur, ou sous les doigts en mode direct).
            if mode == .direct {
                let n = normalize(w.startC)
                cursor = n
                return [.send(.pointer(phase: .move, x: n.x, y: n.y, button: .left, clicks: nil))]
                    + click(n, clicks: 1, button: .right)
            }
            return click(cursor, clicks: 1, button: .right)
        default:
            return []
        }
    }

    // MARK: Géométrie

    static func clamp(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1))
    }

    static func dist(_ a: CGPoint, _ b: CGPoint) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }

    static func centroid(_ pts: [CGPoint]) -> CGPoint {
        let p = Array(pts.prefix(2))
        guard !p.isEmpty else { return .zero }
        return CGPoint(x: p.map(\.x).reduce(0, +) / Double(p.count), y: p.map(\.y).reduce(0, +) / Double(p.count))
    }

    static func spread(_ pts: [CGPoint]) -> Double {
        pts.count >= 2 ? dist(pts[0], pts[1]) : 0
    }
}
