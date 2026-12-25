import SwiftUI

/// A reset the provider offers, with the button that uses it. The button is a limit bar: it shows
/// what is left of the limits it refills, over the hatching of the part already used. Using the
/// reset fills it up, to the end once the provider confirms, or back down when nothing was used.
public struct UsageResetCard: View {
    @Environment(\.colorScheme) private var scheme
    let choice: UsageResetChoice
    /// Name of the account, when its provider shows several.
    let account: String?
    let accountKey: String
    let base: URL
    /// What is left of the limits it refills, 0...1.
    let level: Double
    let accent: Color
    let canManage: Bool
    /// The limits must be read again.
    let onChange: @MainActor () async -> Void

    @State private var confirming = false
    @State private var phase: UsageResetButton.Phase = .idle
    @State private var status: String?

    public init(choice: UsageResetChoice, account: String?, accountKey: String, base: URL, level: Double,
                accent: Color, canManage: Bool, onChange: @escaping @MainActor () async -> Void) {
        self.choice = choice
        self.account = account
        self.accountKey = accountKey
        self.base = base
        self.level = level
        self.accent = accent
        self.canManage = canManage
        self.onChange = onChange
    }

    #if os(macOS)
    private static let titleFont = TextFont(13, weight: .medium)
    private static let detailFont = TextFont(12)
    #else
    private static let titleFont = TextFont.native(.subheadline.weight(.semibold))
    private static let detailFont = TextFont.native(.footnote)
    #endif

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            #if os(macOS)
            HStack(spacing: 16) {
                words
                Spacer(minLength: 0)
                if canManage { button.frame(width: 172) }
            }
            #else
            words
            if canManage { button }
            #endif
            if !canManage {
                note("This connection cannot manage provider accounts.")
            } else if let status {
                note(status).transition(.opacity)
            }
        }
        .animation(FMotion.snappy, value: status)
        .haptic(trigger: phase) { _, new in new == .done ? .success : nil }
        .alert(choice.title, isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Use reset") { Task { await use() } }
        } message: {
            Text("\(choice.detail) This uses 1 reset and cannot be undone.")
        }
    }

    private var words: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            let summary = choice.summary(nowMs: Int64(ctx.date.timeIntervalSince1970 * 1000))
            VStack(alignment: .leading, spacing: 2) {
                Text(account.map { "\(choice.title) · \($0)" } ?? choice.title)
                    .textFont(Self.titleFont).foregroundStyle(FStyle.fg(scheme))
                Text(summary).textFont(Self.detailFont).monospacedDigit().foregroundStyle(FStyle.fgMuted(scheme))
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).textFont(Self.detailFont).foregroundStyle(FStyle.fgMuted(scheme)).fixedSize(horizontal: false, vertical: true)
    }

    private var button: some View {
        UsageResetButton(phase: phase, level: level, accent: accent) { confirming = true }
            .accessibilityLabel(phase == .idle ? "Use \(choice.title)" : phase.title)
            .accessibilityHint(choice.detail)
    }

    private func use() async {
        guard phase == .idle else { return }
        status = nil
        phase = .working
        let answer = await UsageResetClient.use(choice, account: accountKey, base: base)
        AccessibilityNotification.Announcement(answer.message).post()
        guard answer.refilled else {
            Haptics.warning()
            phase = .idle
            status = answer.message
            if answer.outcome != .failed && answer.outcome != .busy { await onChange() }
            return
        }
        phase = .done
        // The full bar stays long enough to be seen: the new limits then take its place.
        try? await Task.sleep(for: .seconds(1.8))
        await onChange()
        phase = .idle
    }
}

/// The refill button alone (`UsageResetCard` runs it).
struct UsageResetButton: View {
    enum Phase: Equatable {
        case idle, working, done

        var title: String {
            switch self {
            case .idle: String(localized: "Use reset")
            case .working: String(localized: "Refilling…")
            case .done: String(localized: "Refilled")
            }
        }
    }

    @Environment(\.colorScheme) private var scheme
    let phase: Phase
    let level: Double
    let accent: Color
    let action: () -> Void
    @State private var hovered = false

    #if os(macOS)
    private static let height: CGFloat = 32
    private static let font = TextFont(12.5, weight: .semibold)
    #else
    private static let height: CGFloat = 50
    private static let font = TextFont.native(.callout.weight(.semibold))
    #endif

    /// While the provider answers, the bar climbs without reaching the end: only an answer fills it.
    private var shown: Double {
        switch phase {
        case .idle: level
        case .working: max(level, 0.86)
        case .done: 1
        }
    }

    private var fillMotion: Animation {
        phase == .working && !FMotion.reduced ? .timingCurve(0.12, 0.7, 0.2, 1, duration: 6) : FMotion.spring
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                mark
                Text(phase.title)
                    .textFont(Self.font).foregroundStyle(FStyle.fg(scheme))
                    .contentTransition(.opacity)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
                    // Centred in the button, not in what the mark leaves.
                    .padding(.trailing, Self.height)
            }
            .frame(minHeight: Self.height)
            .background { bar }
            .clipShape(Capsule())
            .overlay { Capsule().strokeBorder(accent.opacity(phase == .idle && !hovered ? 0.45 : 0.9), lineWidth: 1) }
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .disabled(phase != .idle)
        .onHover { hovered = $0 }
        .animation(FMotion.snappy, value: hovered)
        .animation(FMotion.snappy, value: phase)
    }

    private var bar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                FStyle.fg(scheme).opacity(0.05)
                Hatch().stroke(FStyle.fg(scheme).opacity(0.09), lineWidth: 1)
                // Under the pointer: where the reset takes the bar.
                accent.opacity(hovered && phase == .idle ? 0.18 : 0)
                FStyle.canvas(scheme)
                    .overlay(LinearGradient(colors: [accent.opacity(0.6), accent.opacity(0.4)], startPoint: .leading, endPoint: .trailing))
                    .frame(width: geo.size.width * shown)
                    .animation(fillMotion, value: shown)
            }
        }
    }

    private var mark: some View {
        ZStack {
            Circle().fill(accent)
            if phase == .done { Ripple(color: accent) }
            Spin(on: phase == .working) {
                Image(systemName: phase == .done ? "checkmark" : "arrow.counterclockwise")
                    .font(.system(size: Self.height * 0.36, weight: .bold))
                    .foregroundStyle(FStyle.canvas(scheme))
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .padding(4)
        .frame(width: Self.height, height: Self.height)
        .accessibilityHidden(true)
    }

    /// Turns its content backwards, like the arrow it holds, and stops upright.
    private struct Spin<Content: View>: View {
        let on: Bool
        @ViewBuilder let content: Content

        var body: some View {
            if on && !FMotion.reduced {
                TimelineView(.animation) { ctx in
                    content.rotationEffect(.degrees(-ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360))
                }
            } else {
                content
            }
        }
    }

    /// One wave across the bar when the limits are refilled.
    private struct Ripple: View {
        let color: Color
        @State private var out = false

        var body: some View {
            Circle().stroke(color, lineWidth: 2)
                .scaleEffect(out ? 9 : 1)
                .opacity(out || FMotion.reduced ? 0 : 0.8)
                .onAppear { withAnimation(FMotion.reduced ? nil : .easeOut(duration: 0.8)) { out = true } }
        }
    }

    /// The used part of a limit, as in the bars of the Limits page.
    private struct Hatch: Shape {
        func path(in r: CGRect) -> Path {
            Path { p in
                for x in stride(from: -r.height, to: r.width, by: 6) {
                    p.move(to: CGPoint(x: x, y: r.height))
                    p.addLine(to: CGPoint(x: x + r.height, y: 0))
                }
            }
        }
    }

    private struct PressStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .scaleEffect(configuration.isPressed && !FMotion.reduced ? 0.97 : 1)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(FMotion.snappy, value: configuration.isPressed)
        }
    }
}
