import SwiftUI

/// Compact connection status shown above the composer on iPhone and Mac: a small centered capsule
/// on a material, a status mark, one short line, an optional elapsed time and an optional action
/// ("Retry"). Every connection state (connecting, reconnecting, failed, back online) uses it, so
/// they share one size, one type scale and one motion.
public struct StatusCapsule: View {
    public enum Tone: Equatable, Sendable {
        /// Under way (connecting, reconnecting): amber dot with a soft pulse.
        case progress
        /// Failed or offline: red dot, still.
        case failure
        /// Back online: green check.
        case success
    }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tone: Tone
    let title: String
    let detail: String?
    let actionTitle: String?
    let action: (() -> Void)?

    public init(tone: Tone, title: String, detail: String? = nil, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.tone = tone
        self.title = title
        self.detail = detail
        self.actionTitle = actionTitle
        self.action = action
    }

    /// Height of the capsule, also the minimum tap height of its action.
    public static let height: CGFloat = 32

    /// Status colors, readable on dark and light materials.
    public static func color(_ tone: Tone, _ scheme: ColorScheme) -> Color {
        switch tone {
        case .progress: return scheme == .dark ? FStyle.hex(0xFFB020) : FStyle.hex(0xD97706)
        case .failure: return scheme == .dark ? FStyle.hex(0xFF6467) : FStyle.hex(0xDC2626)
        case .success: return scheme == .dark ? FStyle.hex(0x4ADE80) : FStyle.hex(0x16A34A)
        }
    }

    public var body: some View {
        HStack(spacing: 8) {
            StatusMark(tone: tone, animated: !reduceMotion)
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(FStyle.textStrong(scheme).opacity(0.92))
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(FStyle.fgMuted(scheme))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentTransition(.numericText())
            }
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(FStyle.textStrong(scheme))
                        .padding(.horizontal, 12)
                        .frame(height: Self.height - 8)
                        .background(FStyle.textStrong(scheme).opacity(scheme == .dark ? 0.10 : 0.07), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(StatusCapsulePressStyle())
                .accessibilityLabel(actionTitle == "Retry" ? "Retry now" : actionTitle)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, actionTitle != nil && action != nil ? 4 : 12)
        .frame(height: Self.height)
        // Liquid Glass on macOS / iOS 26 (FondationUI); material and hairline before.
        .fondationGlass(Capsule())
        .shadow(color: .black.opacity(scheme == .dark ? 0.22 : 0.06), radius: 10, y: 3)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }
}

public extension StatusCapsule.Tone {
    /// Matching FondationUI tone, for pills and messages that echo a connection state.
    var fTone: FTone {
        switch self {
        case .progress: return .warning
        case .failure: return .danger
        case .success: return .success
        }
    }
}

public extension AnyTransition {
    /// Appearance of a status capsule: rises a little and fades in; fades out in place.
    static var statusCapsule: AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(y: 8)).combined(with: .scale(scale: 0.96, anchor: .bottom)),
                    removal: .opacity.combined(with: .scale(scale: 0.98, anchor: .bottom)))
    }
}

/// Status mark of a capsule: pulsing dot, still dot, or check.
public struct StatusMark: View {
    @Environment(\.colorScheme) private var scheme
    let tone: StatusCapsule.Tone
    let animated: Bool
    @State private var on = false

    public init(tone: StatusCapsule.Tone, animated: Bool = true) {
        self.tone = tone
        self.animated = animated
    }

    public var body: some View {
        let color = StatusCapsule.color(tone, scheme)
        ZStack {
            switch tone {
            case .success:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(color)
            case .progress:
                if animated {
                    Circle().fill(color.opacity(0.45))
                        .frame(width: 14, height: 14)
                        .scaleEffect(on ? 1 : 0.43)
                        .opacity(on ? 0 : 1)
                        .animation(.easeOut(duration: 1.4).repeatForever(autoreverses: false), value: on)
                }
                Circle().fill(color).frame(width: 6, height: 6)
            case .failure:
                Circle().fill(color).frame(width: 6, height: 6)
            }
        }
        .frame(width: 14, height: 14)
        .onAppear { on = true }
        .accessibilityHidden(true)
    }
}

private struct StatusCapsulePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
