import SwiftUI

/// A button that is only a mark (a cross, a pencil). A plain button takes the touch on what it draws: a thin
/// mark is hard to hit, and over the conversation the touch goes to the scroll view under it. This one takes the
/// touch in the whole square.
public struct IconTouchStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    let target: CGFloat

    public init(target: CGFloat = DataMetrics.minTarget) { self.target = target }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: target, minHeight: target)
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.5 : 1)
    }
}

extension View {
    /// For a button whose label is `side` points wide and high: it keeps that room in its row, and takes the
    /// touch in the square of `target` points around it (44 on iPhone and iPad, 28 on the Mac).
    public func iconTouch(_ side: CGFloat, target: CGFloat = DataMetrics.minTarget) -> some View {
        buttonStyle(IconTouchStyle(target: target)).padding(-max(0, target - side) / 2)
    }
}
