import SwiftUI

/// A word-sized chart: a line (with a soft fill) or bars, the last value dotted, no axes.
/// Drawn with `Path` (not Swift Charts) so dozens fit in a list cheaply. Hidden from VoiceOver:
/// the row around it carries the numbers.
public struct Sparkline: View {
    public enum Style: Sendable { case line, bars }

    let values: [Double]
    let style: Style
    let hue: DataHue
    let zeroBased: Bool
    @Environment(\.colorScheme) private var scheme

    public init(_ values: [Double], style: Style = .line, hue: DataHue, zeroBased: Bool? = nil) {
        self.values = values.filter(\.isFinite)
        self.style = style
        self.hue = hue
        self.zeroBased = zeroBased ?? (style == .bars)
    }

    public var body: some View {
        GeometryReader { geo in
            let pts = SparklineMath.points(values, in: geo.size, zeroBased: zeroBased)
            let mark = hue.mark(scheme)
            switch style {
            case .line:
                ZStack {
                    SparklineMath.area(pts, height: geo.size.height)
                        .fill(LinearGradient(colors: [mark.opacity(scheme == .dark ? 0.28 : 0.2), mark.opacity(0)],
                                             startPoint: .top, endPoint: .bottom))
                    SparklineMath.line(pts)
                        .stroke(mark, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                    if let last = pts.last {
                        Circle().fill(mark).frame(width: 5, height: 5)
                            .overlay(Circle().stroke(DataSurface.card(scheme), lineWidth: 1.5))
                            .position(last)
                    }
                }
            case .bars:
                let w = geo.size.width / CGFloat(max(values.count, 1))
                ForEach(Array(pts.enumerated()), id: \.offset) { i, p in
                    RoundedRectangle(cornerRadius: min(1.5, w * 0.3))
                        .fill(mark.opacity(i == pts.count - 1 ? 1 : (scheme == .dark ? 0.78 : 0.55)))
                        .frame(width: max(1, w * 0.62), height: max(1, geo.size.height - p.y))
                        .position(x: p.x, y: (geo.size.height + p.y) / 2)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Sparkline geometry, tested.
public enum SparklineMath {
    /// Values mapped into `size`, oldest left. Bars sit in the middle of their slot; one point sits in
    /// the middle. A flat series draws at mid-height (or the top when zero based and non-zero).
    public static func points(_ values: [Double], in size: CGSize, zeroBased: Bool) -> [CGPoint] {
        guard !values.isEmpty, size.width > 0, size.height > 0 else { return [] }
        var lo = zeroBased ? min(0, values.min() ?? 0) : (values.min() ?? 0)
        var hi = values.max() ?? 0
        // A line never stretches a small wobble to full height: the span is at least 20 % of the
        // level (78.0 to 78.6 kg reads nearly flat, as it is).
        if !zeroBased {
            let minSpan = abs(lo + hi) / 2 * 0.2
            if hi - lo < minSpan {
                let mid = (lo + hi) / 2
                lo = mid - minSpan / 2
                hi = mid + minSpan / 2
            }
        }
        let span = hi - lo
        let inset: CGFloat = 2.5
        let h = size.height - inset * 2
        let n = values.count
        return values.enumerated().map { i, v in
            let x: CGFloat = n == 1 ? size.width / 2 : (zeroBased ? (CGFloat(i) + 0.5) * size.width / CGFloat(n)
                                                                    : inset + CGFloat(i) * (size.width - inset * 2) / CGFloat(n - 1))
            let t = span > .ulpOfOne ? (v - lo) / span : (zeroBased && hi > 0 ? 1 : 0.5)
            return CGPoint(x: x, y: inset + h * (1 - CGFloat(t)))
        }
    }

    /// A smooth line through the points (midpoint quadratic curves: no overshoot past the data).
    static func line(_ pts: [CGPoint]) -> Path {
        var p = Path()
        guard let first = pts.first else { return p }
        p.move(to: first)
        guard pts.count > 2 else {
            for q in pts.dropFirst() { p.addLine(to: q) }
            return p
        }
        for i in 1..<pts.count {
            let prev = pts[i - 1], cur = pts[i]
            let mid = CGPoint(x: (prev.x + cur.x) / 2, y: (prev.y + cur.y) / 2)
            if i == 1 { p.addLine(to: mid) } else { p.addQuadCurve(to: mid, control: prev) }
            if i == pts.count - 1 { p.addQuadCurve(to: cur, control: cur) }
        }
        return p
    }

    static func area(_ pts: [CGPoint], height: CGFloat) -> Path {
        var p = line(pts)
        guard let first = pts.first, let last = pts.last, pts.count > 1 else { return Path() }
        p.addLine(to: CGPoint(x: last.x, y: height))
        p.addLine(to: CGPoint(x: first.x, y: height))
        p.closeSubpath()
        return p
    }
}

#Preview("Sparkline") {
    VStack(spacing: 16) {
        Sparkline([3, 5, 4, 6, 8, 7, 9, 8, 10], hue: .red).frame(width: 96, height: 32)
        Sparkline([3, 5, 4, 6, 8, 7, 9], style: .bars, hue: .orange).frame(width: 96, height: 32)
    }
    .padding()
}
