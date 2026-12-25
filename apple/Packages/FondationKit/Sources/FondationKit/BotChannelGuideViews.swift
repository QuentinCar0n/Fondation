import SwiftUI

// [BOT-10] Pieces of the channel cards, the same on the Mac and iOS: the status in the card
// header and one numbered guide line that checks itself.

#if os(macOS)
private enum GuideFont {
    static let title = TextFont(13)
    static let detail = TextFont(12)
    static let number = TextFont(11, weight: .semibold)
    static let mark: CGFloat = 20
}
#else
private enum GuideFont {
    static let title = TextFont.native(.subheadline)
    static let detail = TextFont.native(.footnote)
    /// In a circle of a fixed size: stops before it leaves it (#21).
    static let number = TextFont.glyph(.caption, weight: .semibold)
    static let mark: CGFloat = 24
}
#endif

/// "● Connected" on the right of a channel card's title.
public struct BotChannelStatusBadge: View {
    let text: String
    let tone: BotChannelTone

    public init(_ status: BotChannelStatusDTO?, enabled: Bool) {
        let h = BotChannelGuide.header(status, enabled: enabled)
        text = h.text
        tone = h.tone
    }

    public var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(verbatim: text).textFont(GuideFont.detail).fontWeight(.medium)
                .foregroundStyle(tone == .error ? FondationPalette.diffRed : Color.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Status: \(text)")
    }

    private var color: Color {
        switch tone {
        case .connected: FondationPalette.doneGreen
        case .error: FondationPalette.diffRed
        case .pending: FondationPalette.amber
        case .off: Color.secondary.opacity(0.6)
        }
    }
}

/// One guide line: number (or check), title, result on the right, then `accessory` (a link or a
/// button the host adds, such as "Open Settings").
public struct BotChannelStepRow<Accessory: View>: View {
    let step: BotChannelGuideStep
    let accessory: Accessory
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(_ step: BotChannelGuideStep, @ViewBuilder accessory: () -> Accessory) {
        self.step = step
        self.accessory = accessory()
    }

    public var body: some View {
        // Accessibility text sizes: the words take the width, their button goes under them.
        let large = typeSize.isAccessibilitySize
        HStack(alignment: large ? .top : .center, spacing: 10) {
            mark
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: step.title).textFont(GuideFont.title)
                    .foregroundStyle(step.state == .done ? Color.secondary : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = step.detail {
                    Text(verbatim: detail).textFont(GuideFont.detail)
                        .foregroundStyle(step.state == .needsAction ? FondationPalette.amber : Color.secondary)
                        .lineLimit(large ? 3 : 1).truncationMode(.middle)
                }
                if large { accessory }
            }
            Spacer(minLength: 8)
            if !large { accessory }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Step \(step.number), \(step.title), \(stateWord)\(step.detail.map { ", \($0)" } ?? "")")
    }

    private var stateWord: String {
        switch step.state {
        case .done: "done"
        case .todo: "to do"
        case .needsAction: "needs you"
        }
    }

    @ViewBuilder
    private var mark: some View {
        ZStack {
            switch step.state {
            case .done:
                Circle().fill(FondationPalette.doneGreen)
                Image(systemName: "checkmark").textFont(GuideFont.number).foregroundStyle(.white)
            case .needsAction:
                Circle().stroke(FondationPalette.amber, lineWidth: 1.5)
                Text(verbatim: "\(step.number)").textFont(GuideFont.number).foregroundStyle(FondationPalette.amber)
            case .todo:
                Circle().stroke(Color.secondary.opacity(0.5), lineWidth: 1)
                Text(verbatim: "\(step.number)").textFont(GuideFont.number).foregroundStyle(.secondary)
            }
        }
        .frame(width: GuideFont.mark, height: GuideFont.mark)
        .accessibilityHidden(true)
    }
}

public extension BotChannelStepRow where Accessory == EmptyView {
    init(_ step: BotChannelGuideStep) { self.init(step) { EmptyView() } }
}

/// A template's face in the New bot sheet: the mascot on the template's tint.
public struct BotTemplateFace: View {
    let template: BotTemplate
    let size: CGFloat

    public init(_ template: BotTemplate, size: CGFloat) {
        self.template = template
        self.size = size
    }

    public var body: some View {
        ZStack {
            Circle().fill(BotCreationText.tint(template).color)
            Image(BotStyle.mascotAsset)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .scaleEffect(1.22)
                .frame(width: size, height: size)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

/// The dots on top of the New bot sheet: one per step, the current one wider.
public struct BotCreationStepDots: View {
    let count: Int
    let current: Int

    public init(count: Int, current: Int) {
        self.count = count
        self.current = current
    }

    public var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<count, id: \.self) { i in
                Capsule()
                    .fill(i <= current ? Color.primary.opacity(i == current ? 0.85 : 0.35) : Color.secondary.opacity(0.25))
                    .frame(width: i == current ? 16 : 6, height: 6)
            }
        }
        .animation(.snappy(duration: 0.28), value: current)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current + 1) of \(count)")
    }
}
