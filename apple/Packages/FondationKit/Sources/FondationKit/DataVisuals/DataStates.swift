import SwiftUI

/// Empty, loading and error states of a data card or screen. Same card surface as the content they
/// stand in for, so the layout does not jump when data arrives.

/// Nothing to show yet: a symbol in the hue's wash, a title, one sentence, an optional action.
public struct DataEmptyState: View {
    let symbol: String
    let hue: DataHue
    let title: String
    let message: String
    let actionTitle: String?
    let action: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    public init(symbol: String, hue: DataHue = .graphite, title: String, message: String,
                actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.symbol = symbol
        self.hue = hue
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .textFont(.style(.title2, weight: .semibold))
                .foregroundStyle(hue.ink(scheme))
                .frame(width: 56, height: 56)
                .background(Circle().fill(hue.wash(scheme)))
                .accessibilityHidden(true)
            VStack(spacing: 4) {
                Text(title).textFont(.style(.headline)).foregroundStyle(DataSurface.primary(scheme))
                Text(message).textFont(.style(.subheadline)).foregroundStyle(DataSurface.secondary(scheme))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle).textFont(.style(.subheadline, weight: .semibold))
                        .padding(.horizontal, 16)
                        .frame(minHeight: DataMetrics.minTarget)
                        .foregroundStyle(FStyle.onAccent(scheme))
                        .background(Capsule().fill(DataHue.accent.mark(scheme)))
                        .contentShape(Capsule())
                }
                .buttonStyle(DataCardPressStyle())
                .padding(.top, 4)
            }
        }
        .padding(.vertical, 28)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// Loading: grey blocks the size of the content, with a slow shimmer (static with Reduce Motion).
public struct DataSkeleton: View {
    let lines: Int
    let chart: Bool
    @State private var phase: CGFloat = -1
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dataStill) private var still

    public init(lines: Int = 2, chart: Bool = true) {
        self.lines = lines
        self.chart = chart
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            block(width: 90, height: 12)
            block(width: 140, height: 26)
            ForEach(0..<max(0, lines - 1), id: \.self) { _ in block(width: 200, height: 10) }
            if chart { block(width: nil, height: 72) }
        }
        .overlay {
            if !reduceMotion && !still {
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, DataSurface.card(scheme).opacity(0.55), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.5)
                        .offset(x: phase * geo.size.width * 1.5)
                }
                .clipped()
                .allowsHitTesting(false)
            }
        }
        .onAppear {
            guard !reduceMotion, !still else { return }
            withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { phase = 1 }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading")
    }

    private func block(width: CGFloat?, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(DataSurface.inset(scheme))
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }
}

/// Could not load: what happened in plain words, and Retry.
public struct DataErrorState: View {
    let message: String
    let retry: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    public init(_ message: String, retry: (() -> Void)? = nil) {
        self.message = message
        self.retry = retry
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .textFont(.style(.subheadline, weight: .semibold))
                .foregroundStyle(DataSurface.secondary(scheme))
                .accessibilityHidden(true)
            Text(message).textFont(.style(.subheadline)).foregroundStyle(DataSurface.primary(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let retry {
                Button("Retry", action: retry)
                    .buttonStyle(.plain)
                    .textFont(.style(.subheadline, weight: .semibold))
                    .foregroundStyle(DataHue.accent.ink(scheme))
                    .frame(minHeight: DataMetrics.minTarget)
            }
        }
        .padding(.horizontal, DataMetrics.cardPadding)
        .padding(.vertical, 8)
        .dataCardSurface(scheme)
        .accessibilityElement(children: .combine)
    }
}

#Preview("States") {
    VStack(spacing: 12) {
        DataCard { DataSkeleton() }
        DataCard { DataEmptyState(symbol: "heart.text.square", hue: .red, title: "No health data yet",
                                  message: "Connect Apple Health to see your trends.", actionTitle: "Connect") {} }
        DataErrorState("Could not reach your Mac.") {}
    }
    .padding(16)
    .background(DataSurface.page(.light))
}
