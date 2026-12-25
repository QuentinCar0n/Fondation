import SwiftUI

/// The soft light that crosses a grey placeholder, or a word that says "Working", again and again.
///
/// The loop belongs to the light alone. Started with `withAnimation`, it also took every view that appeared in the
/// same update: the title of a chat faded in every two seconds for as long as the chat was open (#7). Show nothing of
/// this under Reduce Motion. A light that comes back starts again.
public struct ShimmerHighlight: View {
    let color: Color
    /// Width of the light and its two ends, as parts of the width it crosses.
    let width: CGFloat
    let from: CGFloat
    let to: CGFloat
    let seconds: Double
    @State private var moved = false

    public init(_ color: Color, width: CGFloat, from: CGFloat, to: CGFloat, seconds: Double) {
        self.color = color
        self.width = width
        self.from = from
        self.to = to
        self.seconds = seconds
    }

    public var body: some View {
        GeometryReader { geo in
            LinearGradient(colors: [.clear, color, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: geo.size.width * width)
                .offset(x: (moved ? to : from) * geo.size.width)
                .animation(.linear(duration: seconds).repeatForever(autoreverses: false), value: moved)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { moved = true }
    }
}
