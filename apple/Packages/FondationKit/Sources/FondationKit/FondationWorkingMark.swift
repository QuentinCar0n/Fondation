import SwiftUI

// The Fondation mark (two blades of an obelisk split along its spine, apple/Apps/FondationMac/Assets.xcassets/
// FondationMark.imageset/fondation-mark.svg) drawn as vectors, and its "working" motion: each blade turns a
// full revolution around the spine, the right one a beat after the left, then the mark rests. A blade seen
// from the side thins out and darkens, so the turn reads as depth, not as a flat spin.

/// One part of the Fondation mark, in the 100 x 100 space of the SVG, scaled to fit the rect.
public struct FondationMarkShape: Shape {
    public enum Part: Sendable { case left, right, facet }
    public let part: Part

    public init(_ part: Part) { self.part = part }

    /// Points of each part in the SVG space.
    static func points(_ part: Part) -> [CGPoint] {
        switch part {
        case .left: [CGPoint(x: 48.4, y: 9), CGPoint(x: 35.5, y: 65), CGPoint(x: 36.6, y: 72.5), CGPoint(x: 48.4, y: 91)]
        case .right: [CGPoint(x: 51.6, y: 9), CGPoint(x: 64.5, y: 65), CGPoint(x: 63.4, y: 72.5), CGPoint(x: 51.6, y: 91)]
        case .facet: [CGPoint(x: 48.4, y: 9), CGPoint(x: 44.5, y: 26), CGPoint(x: 48.4, y: 30)]
        }
    }

    /// Bounds of the whole mark in the SVG space: the spine sits on the vertical centre.
    static let bounds = CGRect(x: 35.5, y: 9, width: 29, height: 82)

    public func path(in rect: CGRect) -> Path {
        let b = Self.bounds
        let k = min(rect.width / b.width, rect.height / b.height)
        let ox = rect.midX - b.midX * k, oy = rect.midY - b.midY * k
        var p = Path()
        p.addLines(Self.points(part).map { CGPoint(x: ox + $0.x * k, y: oy + $0.y * k) })
        p.closeSubpath()
        return p
    }
}

/// The mark at instant `t` (seconds). Pure: the same `t` always draws the same frame (timeline and frame strips).
public struct FondationWorkingMark: View {
    /// How the mark moves while work runs.
    public enum Motion: String, CaseIterable, Sendable {
        /// Each blade turns a full revolution around the spine, the right one a beat later.
        case rotate
        /// The blades part from the spine like wings, then close.
        case breathe
        /// A band of light climbs the blades from base to tip.
        case sweep
        /// The blades rise from the base, left then right, hold, then fade out and start again.
        case build
        /// The blades rise and settle in turn, like a slow heartbeat.
        case pulse
        /// A thin line draws the outline of each blade, then the blades fill and the line fades.
        case trace
        /// The blades slide along the spine in opposite directions, then lock back together.
        case slide
        /// A spark runs around the outline of the mark.
        case spark
        /// Outlines of the mark grow out of it and fade, like ripples.
        case echo
        /// The blades fold onto the spine, then open again.
        case fold
        /// The mark floats up and down above its shadow.
        case float
        /// Ghost copies of each blade fan out around the spine in depth, like pages, then fold back.
        case fan
        /// The whole mark tips forward in depth and back.
        case tilt
        /// The whole mark flips like a coin, then rests.
        case coin
        /// Each blade breaks into three bands that drift apart and come back together.
        case shards
        /// The blades fill from the base like a liquid with a moving surface.
        case liquid
        /// A soft glow swells behind the mark and fades.
        case halo
        /// The blades fly in from both sides, lock on the spine, hold, then leave.
        case assemble
        /// The mark is a grid of small squares that light up in a wave from the base.
        case pixels
        /// The wings motion with a band of light climbing the blades while they part.
        case wingsLight
        /// The highlight facet slides down the outer edge of each blade in turn.
        case glint
        /// The mark hops and squashes softly as it lands.
        case bounce
        /// A line scans the mark from tip to base, lighting what it passes.
        case scan
    }

    let t: Double
    let size: CGFloat
    let color: Color
    let animated: Bool
    let motion: Motion

    /// Rotation: length of one cycle, the part where the blades turn, and the delay of the right blade.
    static let period = 2.6
    static let turn = 1.25
    static let stagger = 0.22

    public init(t: Double, size: CGFloat, color: Color, animated: Bool = true, motion: Motion = .rotate) {
        self.t = t; self.size = size; self.color = color; self.animated = animated; self.motion = motion
    }

    /// Smootherstep of x clamped to 0...1.
    static func ease(_ x: Double) -> Double {
        let x = min(1, max(0, x))
        return x * x * x * (x * (x * 6 - 15) + 10)
    }

    /// Position in a cycle of `period` seconds, 0..<1.
    static func phase(_ t: Double, _ period: Double, delay: Double = 0) -> Double {
        let r = (t - delay).truncatingRemainder(dividingBy: period)
        return (r < 0 ? r + period : r) / period
    }

    /// Angle of a blade in degrees: one eased revolution, then rest.
    static func angle(t: Double, delay: Double) -> Double {
        ease(phase(t, period, delay: delay) * period / turn) * 360
    }

    public var body: some View {
        Group {
            if !animated { still }
            else {
                switch motion {
                case .rotate: rotate
                case .breathe: breathe
                case .sweep: sweep
                case .build: build
                case .pulse: pulse
                case .trace: trace
                case .slide: slide
                case .spark: spark
                case .echo: echo
                case .fold: fold
                case .float: float
                case .fan: fan
                case .tilt: tilt
                case .coin: coin
                case .shards: shards
                case .liquid: liquid
                case .halo: halo
                case .assemble: assemble
                case .pixels: pixels
                case .wingsLight: wingsLight
                case .glint: glint
                case .bounce: bounce
                case .scan: scan
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    // MARK: Parts

    private func fill(_ part: FondationMarkShape.Part, light: Double = 1) -> some View {
        let (top, bottom) = part == .left ? (0.92, 0.5) : (1.0, 0.72)
        return FondationMarkShape(part)
            .fill(LinearGradient(colors: [color.opacity(top * light), color.opacity(bottom * light)],
                                 startPoint: .top, endPoint: .bottom))
    }

    private func facet(_ opacity: Double = 0.5) -> some View {
        FondationMarkShape(.facet).fill(Color.white.opacity(opacity)).blendMode(.plusLighter)
    }

    private var still: some View {
        ZStack { fill(.left); fill(.right); facet() }
    }

    // MARK: Rotate

    /// Light on a blade: full when it faces the viewer, dimmer seen from the side or from the back.
    private func light(_ angle: Double) -> Double {
        let c = cos(angle * .pi / 180)
        return 0.45 + 0.55 * (c > 0 ? c : abs(c) * 0.75)
    }

    private var rotate: some View {
        let left = Self.angle(t: t, delay: 0)
        let right = Self.angle(t: t, delay: Self.stagger)
        // Anchor .center is the spine: the mark is centred in the frame.
        return ZStack {
            fill(.left, light: light(left)).rotation3DEffect(.degrees(left), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
            fill(.right, light: light(right)).rotation3DEffect(.degrees(right), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
            facet(0.5 * light(left)).rotation3DEffect(.degrees(left), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
        }
    }

    // MARK: Breathe

    private var breathe: some View {
        // 2.2 s: open on the first half, close on the second, eased both ways.
        let p = Self.phase(t, 2.2)
        let e = Self.ease(p < 0.5 ? p * 2 : (1 - p) * 2)
        let tilt = 9 * e, gap = size * 0.05 * e
        return ZStack {
            ZStack { fill(.left); facet(0.5 + 0.3 * e) }
                .rotationEffect(.degrees(-tilt), anchor: .bottom).offset(x: -gap)
            fill(.right).rotationEffect(.degrees(tilt), anchor: .bottom).offset(x: gap)
        }
    }

    // MARK: Sweep

    private var sweep: some View {
        // 1.8 s: the band crosses from below the base to above the tip, then a short rest.
        let p = Self.phase(t, 1.8)
        let y = 1.25 - Self.ease(p / 0.8) * 1.5
        let band = LinearGradient(stops: [.init(color: .clear, location: 0),
                                          .init(color: color, location: 0.5),
                                          .init(color: .clear, location: 1)],
                                  startPoint: UnitPoint(x: 0.5, y: y + 0.22), endPoint: UnitPoint(x: 0.5, y: y - 0.22))
        return ZStack {
            ZStack { fill(.left, light: 0.5); fill(.right, light: 0.5) }
            band.mask { ZStack { FondationMarkShape(.left); FondationMarkShape(.right) } }
            facet(0.25 + 0.4 * max(0, 1 - abs(y - 0.2) * 3))
        }
    }

    // MARK: Build

    private var build: some View {
        // 2.8 s: left rises (0 to 0.25), right rises (0.12 to 0.37), hold, both fade (0.8 to 0.95).
        let p = Self.phase(t, 2.8)
        let l = Self.ease(p / 0.25), r = Self.ease((p - 0.12) / 0.25)
        let fade = 1 - Self.ease((p - 0.8) / 0.15)
        return ZStack {
            ZStack { fill(.left, light: 0.14); fill(.right, light: 0.14) }
            fill(.left).mask(rise(l)).opacity(fade)
            fill(.right).mask(rise(r)).opacity(fade)
            facet(0.55 * Self.ease((p - 0.3) / 0.1) * fade)
        }
    }

    /// Mask that uncovers a blade from the base up to `progress` of its height.
    private func rise(_ progress: Double) -> some View {
        GeometryReader { g in
            Rectangle().frame(height: g.size.height * progress).frame(maxHeight: .infinity, alignment: .bottom)
        }
    }

    // MARK: Pulse

    private var pulse: some View {
        // 1.6 s heartbeat: left beats, right answers a beat later, then rest.
        func beat(_ delay: Double) -> Double {
            let p = Self.phase(t, 1.6, delay: delay)
            return p < 0.3 ? sin(p / 0.3 * .pi) : 0
        }
        let l = beat(0), r = beat(0.18)
        return ZStack {
            ZStack { fill(.left, light: 0.7 + 0.3 * l); facet(0.4 + 0.4 * l) }
                .scaleEffect(x: 1, y: 1 + 0.1 * l, anchor: .bottom)
            fill(.right, light: 0.7 + 0.3 * r)
                .scaleEffect(x: 1, y: 1 + 0.1 * r, anchor: .bottom)
        }
    }

    // MARK: Trace

    private func outline(_ from: Double, _ to: Double, width: CGFloat) -> some View {
        let style = StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
        return ZStack {
            FondationMarkShape(.left).trim(from: from, to: to).stroke(color, style: style)
            FondationMarkShape(.right).trim(from: from, to: to).stroke(color, style: style)
        }
    }

    private var trace: some View {
        // 2.6 s: draw the outline (0 to 0.45), fill (0.4 to 0.6), hold, everything fades (0.85 to 1).
        let p = Self.phase(t, 2.6)
        let draw = Self.ease(p / 0.45), filled = Self.ease((p - 0.4) / 0.2)
        let fade = 1 - Self.ease((p - 0.85) / 0.15)
        return ZStack {
            ZStack { fill(.left); fill(.right); facet() }.opacity(filled * fade)
            outline(0, draw, width: max(1, size * 0.025)).opacity((1 - filled * 0.7) * fade)
        }
    }

    // MARK: Slide

    private var slide: some View {
        // 2.2 s: left slides up and right down (0 to 0.4), back together (0.4 to 0.8), rest.
        let p = Self.phase(t, 2.2)
        let e = p < 0.4 ? Self.ease(p / 0.4) : 1 - Self.ease((p - 0.4) / 0.4)
        let d = size * 0.12 * e
        return ZStack {
            ZStack { fill(.left); facet(0.5 + 0.3 * e) }.offset(y: -d)
            fill(.right).offset(y: d)
        }
    }

    // MARK: Spark

    private var spark: some View {
        // 1.6 s per lap: a short bright segment runs the outline, the mark stays dim.
        let p = Self.phase(t, 1.6)
        let len = 0.14
        let w = max(1.2, size * 0.035)
        func seg(_ part: FondationMarkShape.Part) -> some View {
            let a = p, b = p + len
            let style = StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round)
            return ZStack {
                FondationMarkShape(part).trim(from: a, to: min(1, b)).stroke(color, style: style)
                if b > 1 { FondationMarkShape(part).trim(from: 0, to: b - 1).stroke(color, style: style) }
            }
        }
        return ZStack {
            ZStack { fill(.left, light: 0.45); fill(.right, light: 0.45) }
            ZStack { seg(.left); seg(.right) }.blur(radius: w * 1.5).opacity(0.8)
            ZStack { seg(.left); seg(.right) }
        }
    }

    // MARK: Echo

    private var echo: some View {
        // Two ripples 0.9 s apart, each grows for 1.8 s and fades.
        ZStack {
            ForEach(0..<2, id: \.self) { i in
                let p = Self.phase(t, 1.8, delay: Double(i) * 0.9)
                outline(0, 1, width: max(0.8, size * 0.018))
                    .scaleEffect(1 + 0.45 * Self.ease(p))
                    .opacity(0.6 * (1 - p))
            }
            ZStack { fill(.left); fill(.right); facet() }
        }
    }

    // MARK: Fold

    private var fold: some View {
        // 2.4 s: the blades close onto the spine (0 to 0.35), open again (0.4 to 0.75), rest.
        let p = Self.phase(t, 2.4)
        let c = p < 0.375 ? Self.ease(p / 0.35) : 1 - Self.ease((p - 0.4) / 0.35)
        let w = 1 - 0.85 * c
        return ZStack {
            ZStack { fill(.left, light: 1 - 0.35 * c); facet(0.5 * w) }.scaleEffect(x: w, y: 1, anchor: .center)
            fill(.right, light: 1 - 0.2 * c).scaleEffect(x: w, y: 1, anchor: .center)
        }
    }

    // MARK: Float

    private var float: some View {
        // 2.4 s: rise and fall on a sine, the shadow shrinks as the mark rises.
        let s = 0.5 + 0.5 * sin(Self.phase(t, 2.4) * 2 * .pi)
        let lift = size * 0.08 * s
        return ZStack {
            Ellipse().fill(color.opacity(0.22 - 0.12 * s))
                .frame(width: size * (0.3 - 0.08 * s), height: size * 0.05)
                .blur(radius: size * 0.02)
                .offset(y: size * 0.47)
            ZStack { fill(.left); fill(.right); facet(0.4 + 0.3 * s) }
                .scaleEffect(0.92).offset(y: -lift + size * 0.02)
        }
    }

    // MARK: Fan

    private var fan: some View {
        // 2.4 s: three pages of the left blade turn over the spine onto the right, one after another, then rest.
        let p = Self.phase(t, 2.4)
        return ZStack {
            fill(.left, light: 0.55); fill(.right, light: 0.55)
            ForEach(0..<3, id: \.self) { k in
                let q = (p - Double(k) * 0.1) / 0.45
                let a = Self.ease(q) * 180
                let visible = q > 0 && q < 1
                let c = abs(cos(a * .pi / 180))
                ZStack { fill(.left, light: 0.5 + 0.5 * c); if k == 0 { facet(0.5 * c) } }
                    .rotation3DEffect(.degrees(a), axis: (x: 0, y: 1, z: 0), perspective: 0.55)
                    .opacity(visible ? 1 - 0.25 * Double(k) : 0)
            }
        }
    }

    // MARK: Tilt

    private var tilt: some View {
        // 2.2 s: tip forward (0 to 0.35), back (0.35 to 0.7), rest.
        let p = Self.phase(t, 2.2)
        let e = p < 0.35 ? Self.ease(p / 0.35) : 1 - Self.ease((p - 0.35) / 0.35)
        return ZStack { fill(.left, light: 1 - 0.3 * e); fill(.right, light: 1 - 0.15 * e); facet(0.5 + 0.4 * e) }
            .rotation3DEffect(.degrees(50 * e), axis: (x: 1, y: 0, z: 0), anchor: .bottom, perspective: 0.6)
    }

    // MARK: Coin

    private var coin: some View {
        // 2.0 s: one half turn in 0.7 s (the mark is symmetric, so it lands as it left), then rest.
        let a = Self.ease(Self.phase(t, 2.0) * 2.0 / 0.7) * 180
        let l = 0.55 + 0.45 * abs(cos(a * .pi / 180))
        return ZStack { fill(.left, light: l); fill(.right, light: l); facet(0.5 * l) }
            .rotation3DEffect(.degrees(a), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
    }

    // MARK: Shards

    private var shards: some View {
        // 2.4 s: bands drift out one after another, then come back.
        let p = Self.phase(t, 2.4)
        return ZStack {
            ForEach(0..<3, id: \.self) { i in
                let d = Double(i) * 0.07
                let q = p - d
                let e = q < 0.35 ? Self.ease(q / 0.3) : 1 - Self.ease((q - 0.4) / 0.3)
                let push = size * 0.07 * e * Double(i + 1) / 2
                let band = band(i)
                ZStack { fill(.left); if i == 0 { facet() } }.mask(band).offset(x: -push, y: -push * 0.3)
                fill(.right).mask(band).offset(x: push, y: -push * 0.3)
            }
        }
    }

    /// Horizontal band `i` of three (top to bottom), as a mask over the mark frame.
    private func band(_ i: Int) -> some View {
        GeometryReader { g in
            let h = g.size.height
            // The mark spans 9...91 of 100 vertically; cut it at about a third and two thirds.
            let cuts: [CGFloat] = [0, 0.4, 0.66, 1]
            Rectangle().frame(height: h * (cuts[i + 1] - cuts[i])).offset(y: h * cuts[i])
        }
    }

    // MARK: Liquid

    private var liquid: some View {
        // 3.0 s: fill to the tip (0 to 0.7), drain (0.75 to 1).
        let p = Self.phase(t, 3.0)
        let level = p < 0.72 ? Self.ease(p / 0.7) : 1 - Self.ease((p - 0.75) / 0.25)
        let wave = t * 5
        return ZStack {
            ZStack { fill(.left, light: 0.16); fill(.right, light: 0.16) }
            ZStack { fill(.left); fill(.right); facet(0.5 * level) }
                .mask {
                    GeometryReader { g in
                        Path { path in
                            let w = g.size.width, h = g.size.height
                            // From the base (y 91 of 100) up to the tip (y 9).
                            let top = h * (0.93 - 0.88 * level)
                            path.move(to: CGPoint(x: 0, y: h))
                            for x in stride(from: 0, through: w, by: 1) {
                                let y = top + sin(Double(x / w) * .pi * 3 + wave) * h * 0.02
                                path.addLine(to: CGPoint(x: x, y: y))
                            }
                            path.addLine(to: CGPoint(x: w, y: h))
                            path.closeSubpath()
                        }
                    }
                }
        }
    }

    // MARK: Halo

    private var halo: some View {
        // 2.0 s: the glow swells and fades on a sine.
        let s = 0.5 - 0.5 * cos(Self.phase(t, 2.0) * 2 * .pi)
        return ZStack {
            ZStack {
                FondationMarkShape(.left).fill(color.opacity(0.55 * s))
                FondationMarkShape(.right).fill(color.opacity(0.55 * s))
            }
                .scaleEffect(1.05 + 0.12 * s)
                .blur(radius: size * (0.05 + 0.07 * s))
            ZStack { fill(.left, light: 0.8 + 0.2 * s); fill(.right, light: 0.8 + 0.2 * s); facet(0.4 + 0.4 * s) }
        }
    }

    // MARK: Assemble

    private var assemble: some View {
        // 2.8 s: fly in (0 to 0.3), hold (to 0.75), fly out (0.75 to 0.95).
        let p = Self.phase(t, 2.8)
        let inE = Self.ease(p / 0.3), outE = Self.ease((p - 0.75) / 0.2)
        let d = size * 0.35 * ((1 - inE) + outE)
        let o = inE * (1 - outE)
        return ZStack {
            ZStack { fill(.left); facet(0.5 * inE) }.offset(x: -d).opacity(o)
            fill(.right).offset(x: d).opacity(o)
        }
    }

    // MARK: Pixels

    private var pixels: some View {
        // 1.8 s: a wave of light climbs the grid; cells near the wave front are bright.
        let p = Self.phase(t, 1.8)
        let front = 1.15 - p * 1.4
        return ZStack {
            ZStack { fill(.left); fill(.right) }
                .mask {
                    Canvas { ctx, sz in
                        let cell = max(2, sz.width / 22)
                        var y: CGFloat = 0
                        while y < sz.height {
                            var x: CGFloat = 0
                            while x < sz.width {
                                let ny = Double(y / sz.height)
                                let jitter = Double((Int(x / cell) * 37 + Int(y / cell) * 11) % 7) / 40
                                let lit = max(0.18, 1 - abs(ny - front + jitter) * 5)
                                ctx.fill(Path(CGRect(x: x + 0.5, y: y + 0.5, width: cell - 1, height: cell - 1)),
                                         with: .color(.white.opacity(lit)))
                                x += cell
                            }
                            y += cell
                        }
                    }
                }
        }
    }

    // MARK: Wings with light

    private var wingsLight: some View {
        let p = Self.phase(t, 2.2)
        let e = Self.ease(p < 0.5 ? p * 2 : (1 - p) * 2)
        let tilt = 9 * e, gap = size * 0.05 * e
        let y = 1.2 - Self.ease(p / 0.7) * 1.45
        func light(_ part: FondationMarkShape.Part) -> some View {
            ZStack {
                fill(part, light: 0.65)
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: color, location: 0.5),
                                       .init(color: .clear, location: 1)],
                               startPoint: UnitPoint(x: 0.5, y: y + 0.2), endPoint: UnitPoint(x: 0.5, y: y - 0.2))
                    .mask(FondationMarkShape(part))
            }
        }
        return ZStack {
            ZStack { light(.left); facet(0.4 + 0.4 * e) }
                .rotationEffect(.degrees(-tilt), anchor: .bottom).offset(x: -gap)
            light(.right).rotationEffect(.degrees(tilt), anchor: .bottom).offset(x: gap)
        }
    }

    // MARK: Glint

    private var glint: some View {
        // 2.0 s: a bright facet slides down the left edge (0 to 0.4), then the right edge (0.4 to 0.8), rest.
        let p = Self.phase(t, 2.0)
        let side: FondationMarkShape.Part = p < 0.4 ? .left : .right
        let q = p < 0.4 ? p / 0.4 : (p - 0.4) / 0.4
        let y = Self.ease(q)
        let shine = p < 0.8 ? sin(q * .pi) : 0
        return ZStack {
            fill(.left, light: 0.75); fill(.right, light: 0.75)
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.5),
                                   .init(color: .clear, location: 1)],
                           startPoint: UnitPoint(x: side == .left ? 0 : 1, y: y - 0.18),
                           endPoint: UnitPoint(x: 0.5, y: y + 0.18))
                .mask(FondationMarkShape(side))
                .opacity(shine)
                .blendMode(.plusLighter)
        }
    }

    // MARK: Bounce

    private var bounce: some View {
        // 1.4 s: hop on a parabola (0 to 0.5), squash on landing (0.5 to 0.7), rest.
        let p = Self.phase(t, 1.4)
        let hop = p < 0.5 ? 4 * (p / 0.5) * (1 - p / 0.5) : 0
        let squash = p >= 0.5 && p < 0.7 ? sin((p - 0.5) / 0.2 * .pi) : 0
        return ZStack {
            Ellipse().fill(color.opacity(0.2 - 0.12 * hop))
                .frame(width: size * (0.3 - 0.1 * hop), height: size * 0.04)
                .blur(radius: size * 0.015)
                .offset(y: size * 0.46)
            ZStack { fill(.left); fill(.right); facet() }
                .scaleEffect(x: 1 + 0.1 * squash, y: 1 - 0.1 * squash, anchor: .bottom)
                .scaleEffect(0.9)
                .offset(y: -size * 0.12 * hop + size * 0.02)
        }
    }

    // MARK: Scan

    private var scan: some View {
        // 1.8 s: the line goes from tip to base (0 to 0.75), rest.
        let p = Self.phase(t, 1.8)
        let y = 0.07 + Self.ease(p / 0.75) * 0.86
        let on = p < 0.78 ? 1.0 : 0
        return ZStack {
            fill(.left, light: 0.4); fill(.right, light: 0.4)
            ZStack { fill(.left); fill(.right); facet() }
                .mask {
                    LinearGradient(stops: [.init(color: .clear, location: max(0, y - 0.3)), .init(color: .white, location: y),
                                           .init(color: .clear, location: min(1, y + 0.01))],
                                   startPoint: .top, endPoint: .bottom)
                }
                .opacity(on)
            Rectangle().fill(color).frame(width: size * 0.42, height: max(1, size * 0.012))
                .blur(radius: 0.5)
                .offset(y: (y - 0.5) * size)
                .opacity(on * 0.9)
                .mask(ZStack { FondationMarkShape(.left); FondationMarkShape(.right) }.scaleEffect(x: 1.25))
        }
    }
}

/// Standalone animated mark (for search, loading, empty states): runs at 30 fps while on screen, still with Reduce Motion.
public struct FondationProcessingMark: View {
    let size: CGFloat
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false

    public init(size: CGFloat = 28, color: Color = .primary) {
        self.size = size; self.color = color
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !visible || reduceMotion)) { ctx in
            FondationWorkingMark(t: ctx.date.timeIntervalSinceReferenceDate, size: size, color: color, animated: !reduceMotion)
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }
}
