import SwiftUI

// The working state shows once, inline at the end of the thread (issue #5). The floating pill above
// the composer used to add the current step ("Working · 15s · Running tests") and "Setting up"
// while a turn starts: the inline row now carries them, so nothing is lost with the pill.

public enum InlineWorking {
    /// What the inline row adds to "Working": "Setting up" while the turn starts, else the step the
    /// agent is on. Nil when there is nothing to add, or when the row already says it ("Thinking").
    public static func detail(thread: ThreadSummary, items: [TurnItem]) -> String? {
        let rs = thread.runState
        guard rs.isWorking else { return nil }
        if rs.kind == "starting" { return "Setting up" }
        guard let step = ThreadStatusLine.currentStep(items, runId: rs.runId), step != "Thinking" else { return nil }
        return step
    }
}

/// Quiet caption after the inline Working row: "· Running tests".
public struct InlineWorkingDetail: View {
    let text: String
    let color: Color
    @TextSize private var fontSize: CGFloat

    public init(text: String, color: Color, fontSize: CGFloat) {
        self.text = text
        self.color = color
        _fontSize = TextSize(wrappedValue: fontSize)
    }

    public var body: some View {
        Text("· " + text)
            .font(.system(size: fontSize - 1))
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
            .accessibilityIdentifier("fd.thread.workingDetail")
    }
}

/// The inline row while the Mac cannot be reached: nothing proves the turn still runs, so the row
/// reads "Last seen working", still and without a timer.
public struct InlineLastSeenWorking: View {
    let color: Color
    @TextSize private var fontSize: CGFloat

    public init(color: Color, fontSize: CGFloat) {
        self.color = color
        _fontSize = TextSize(wrappedValue: fontSize)
    }

    public var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "clock").font(.system(size: fontSize - 1.5)).frame(width: 16)
            Text("Last seen working").font(.system(size: fontSize - 0.5))
        }
        .foregroundStyle(color)
        .accessibilityElement(children: .combine)
    }
}
