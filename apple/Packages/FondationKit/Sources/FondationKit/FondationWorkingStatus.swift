import SwiftUI

// The live sign of a running turn, inline at the end of the thread (issue #23): no spinner and no
// bar, the Fondation mark turning on its spine (FondationWorkingMark.swift), then the step in words
// ("Running a command", "Editing a file") with a soft light crossing it, then the timer. The step
// crossfades when it changes and the row fades in when the turn starts. Reduce Motion: the mark and
// the words stay still, only the timer moves. The same row on the Mac, the iPhone and the iPad.

public struct FondationWorkingStatus: View {
    let label: String
    let startedAt: Date?
    let fontSize: CGFloat
    let word: Color
    let highlight: Color
    let dim: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var shown = false

    public init(label: String, startedAt: Date?, fontSize: CGFloat, word: Color, highlight: Color, dim: Color) {
        self.label = label
        self.startedAt = startedAt
        self.fontSize = fontSize
        self.word = word
        self.highlight = highlight
        self.dim = dim
    }

    public var body: some View {
        // 30 frames a second while on screen; once a second with Reduce Motion (the timer only).
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 : 1.0 / 30, paused: !visible)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 8) {
                FondationWorkingMark(t: t, size: fontSize + 3, color: word, animated: !reduceMotion)
                    .frame(width: 16)
                FondationWorkingWord(text: label, t: t, base: word, highlight: highlight,
                                     font: .system(size: fontSize), animated: !reduceMotion)
                    .id(label)
                    .transition(.opacity)
                if let startedAt {
                    Text(ElapsedFormat.timer(Int(ctx.date.timeIntervalSince(startedAt))))
                        .font(.system(size: fontSize - 1))
                        .monospacedDigit()
                        .foregroundStyle(dim)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: label)
        }
        .opacity(shown ? 1 : 0)
        .onAppear {
            visible = true
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.35)) { shown = true }
        }
        .onDisappear { visible = false; shown = false }
    }
}

/// The step in words at instant `t`: a soft band of light crosses it every 2.4 s. Pure, for frame strips.
public struct FondationWorkingWord: View {
    let text: String
    let t: Double
    let base: Color
    let highlight: Color
    let font: Font
    let animated: Bool

    public init(text: String, t: Double, base: Color, highlight: Color, font: Font, animated: Bool = true) {
        self.text = text; self.t = t; self.base = base; self.highlight = highlight; self.font = font; self.animated = animated
    }

    public var body: some View {
        let label = Text(text).font(font)
        let x = -0.4 + FondationWorkingMark.phase(t, 2.4) * 1.8
        label
            .foregroundStyle(base)
            .lineLimit(1)
            .overlay {
                if animated {
                    LinearGradient(stops: [.init(color: .clear, location: 0),
                                           .init(color: highlight, location: 0.5),
                                           .init(color: .clear, location: 1)],
                                   startPoint: UnitPoint(x: x - 0.22, y: 0.5), endPoint: UnitPoint(x: x + 0.22, y: 0.5))
                        .mask(label.lineLimit(1))
                }
            }
    }
}
