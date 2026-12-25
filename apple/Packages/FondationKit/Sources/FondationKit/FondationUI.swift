import SwiftUI

// FondationUI: shared building blocks of the simple interface, the same on the Mac and on iOS.
// Minimal, native Apple controls, Liquid Glass where the system offers it (macOS 26 / iOS 26).
// Lot 1 of docs/ui-simplification/PLAN.md. Lots 2 to 6 code against this API; keep it stable.
//
//   FMetrics                                   Layout values, Mac or iOS: rowMinHeight, rowVPadding,
//                                              cornerRadius, hPadding, gap, headerSize, pillHeight.
//   FTone                                      neutral, accent, success, warning, danger, needsYou, proactive.
//                                              `.color` is a semantic system color (.secondary, accent, .green,
//                                              .orange, .red), the one amber, the proactive pink; `.style` is the
//                                              same with `.accent` = environment tint.
//   FStatus (FStatus.swift, FStatusViews.swift) One status vocabulary: word, symbol, tone. FStatusLabel draws it.
//   FPill("Beta", systemImage:, tone:)         Small capsule label, tinted fill (content layer, no glass).
//   view.fPillChrome(tone:, glass:)            The same capsule around any content (a chip with a remove
//                                              button). glass: true for a pill floating over content
//                                              (Liquid Glass on 26, tinted fill before).
//   FEmptyState("No chats", systemImage:,      Empty screen, list or panel: symbol, title, one sentence,
//               message:, working:,            one optional action. working: true shows a spinner after
//               prominent:, action:)           400 ms. prominent: true for a button that fills the screen.
//   FInlineError("Couldn't load", detail:,     One line with a warning mark. The detail opens on demand,
//                retry: { })                   Retry is optional (small prominent button).
//   FInlineError(HumanErrors.describe(...),    Title, one-line cause, Retry, "Details" with the raw text
//                retry: { })                   and Copy (FErrorParts.swift).
//   FSectionHeader("Appearance", footer:)      Group title in sentence case, .secondary, 13 pt Mac / 15 pt iOS,
//                                              optional one-line footer under it.
//   view.fGroupBackground(fill:)               Rounded group behind settings rows (System Settings look).
//   view.fondationGlass(shape, tint:)          Liquid Glass surface for bars, banners, capsules (GlassSurface.swift).
//
// Materials rule: glass (`fondationGlass`) for what floats over content (bars, the composer, status
// capsules, toasts, Live Activities); a solid fill for content itself (thread cards, the approval
// card, lists, settings groups). Never glass on glass.
// Motion and haptics: `FMotion` (Motion.swift, `MobileMotion` in the iOS app) and `Haptics`
// (Haptics.swift, its moment table). No local curves, no direct UIKit generators or sensoryFeedback.
//
// Mac settings (SettingsComponents.swift) and iOS settings (MobileSettingsKit.swift) take their row,
// section and group metrics from FMetrics: change a value here, both apps follow.

// MARK: - Metrics

/// Layout values of the simple interface. Mac: System Settings proportions. iOS: grouped lists.
public enum FMetrics {
    #if os(macOS)
    /// Minimum height of a settings row.
    public static let rowMinHeight: CGFloat = 36
    /// Vertical padding inside a row (above the title, below the detail).
    public static let rowVPadding: CGFloat = 8
    /// Corner radius of a group of rows.
    public static let cornerRadius: CGFloat = 10
    /// Horizontal padding of rows, section headers and separators.
    public static let hPadding: CGFloat = 12
    /// Space between two groups.
    public static let gap: CGFloat = 24
    /// Size of a group title.
    public static let headerSize: CGFloat = 13
    /// Height of a pill.
    public static let pillHeight: CGFloat = 18
    /// Empty state: symbol, title, sentence, height of its button.
    public static let emptyMark: CGFloat = 28
    public static let emptyTitle: CGFloat = 15
    public static let emptyMessage: CGFloat = 13
    public static let emptyAction: CGFloat = 28
    #else
    public static let emptyMark: CGFloat = 36
    public static let emptyTitle: CGFloat = 18
    public static let emptyMessage: CGFloat = 15
    public static let emptyAction: CGFloat = 44
    public static let rowMinHeight: CGFloat = 44
    public static let rowVPadding: CGFloat = 11
    /// Concentric with a 30 pt app icon (8 pt corners) set 11 pt from the edge of a 52 pt row.
    public static let cornerRadius: CGFloat = 19
    public static let hPadding: CGFloat = 16
    public static let gap: CGFloat = 20
    public static let headerSize: CGFloat = 15
    public static let pillHeight: CGFloat = 22
    #endif

    /// Space between a group title and its group.
    public static let headerSpacing: CGFloat = 6
}

// MARK: - Tone

/// Meaning of a pill, a status or a message. Colors are semantic system colors: they follow light,
/// dark, increased contrast and the app tint.
public enum FTone: String, CaseIterable, Sendable {
    case neutral, accent, success, warning, danger
    /// Waiting on the user, only: the single amber of `FStatus.needsYou`.
    case needsYou
    /// The "✦ Proactive" badge only, never a button.
    case proactive

    public var color: Color {
        switch self {
        case .neutral: return .secondary
        case .accent: return FStyle.accentAuto
        case .success: return .green
        case .warning: return .orange
        case .danger: return .red
        case .needsYou: return FStatus.needsYouColor
        case .proactive: return BotProactiveStyle.pink
        }
    }

    /// Same as `color`, except `.accent` follows the environment tint (the theme accent set with
    /// `.tint(...)`), which `Color.accentColor` does not.
    public var style: AnyShapeStyle {
        self == .accent ? AnyShapeStyle(.tint) : AnyShapeStyle(color)
    }
}

// MARK: - Pill

/// Small capsule label ("Beta", "On this Mac", a PR state). A tinted fill, like system tags: pills
/// sit in rows and lists (the content layer), where Apple keeps Liquid Glass off. For a pill that
/// floats over content (a status over a scroll view), use `fPillChrome(tone:glass: true)`.
public struct FPill: View {
    let text: String
    let systemImage: String?
    let tone: FTone

    public init(_ text: String, systemImage: String? = nil, tone: FTone = .neutral) {
        self.text = text
        self.systemImage = systemImage
        self.tone = tone
    }

    public var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage).imageScale(.small)
            }
            Text(text).lineLimit(1)
        }
        .textFont(FPill.font)
        // One line that never wraps: it stops growing before it pushes the row apart.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .foregroundStyle(tone.style)
        .fPillChrome(tone: tone)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    #if os(macOS)
    static let font = TextFont(11, weight: .medium)
    #else
    static let font = TextFont(12, weight: .medium)
    #endif
}

private struct FPillChrome: ViewModifier {
    let tone: FTone
    let glass: Bool

    func body(content: Content) -> some View {
        let padded = content
            .padding(.horizontal, 8)
            .frame(minHeight: FMetrics.pillHeight)
        if glass {
            padded.fondationGlass(Capsule(), tint: tone == .neutral ? nil : tone.color.opacity(0.18))
        } else {
            padded.background(tone.style.opacity(tone == .neutral ? 0.14 : 0.16), in: Capsule())
        }
    }
}

public extension View {
    /// Capsule chrome of `FPill` around any content: same height and padding. `glass`: Liquid Glass
    /// (macOS / iOS 26) for a pill floating over content; off for pills inside rows and lists.
    func fPillChrome(tone: FTone = .neutral, glass: Bool = false) -> some View { modifier(FPillChrome(tone: tone, glass: glass)) }
}

// MARK: - Empty state

/// Empty screen, list or panel: symbol, title, one short sentence and one optional action. The title
/// always reads louder than the sentence under it, on every device. `working` shows a spinner in
/// place of the symbol, and shows nothing during the first 400 ms so a short wait does not flash.
/// `prominent` fills the button with the accent: use it when the button is what fills the screen
/// ("New chat", "Add computer"), not for Retry or Clear filters.
public struct FEmptyState: View {
    let title: String
    let systemImage: String
    let message: String?
    let working: Bool
    let prominent: Bool
    let action: (String, () -> Void)?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var waited = false

    public init(_ title: String, systemImage: String, message: String? = nil, working: Bool = false,
                prominent: Bool = false, action: (String, () -> Void)? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.message = message
        self.working = working
        self.prominent = prominent
        self.action = action
    }

    public var body: some View {
        // The largest text sizes can be taller than a small screen: the button must stay reachable.
        ViewThatFits(in: .vertical) {
            column
            ScrollView { column }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(working && !waited ? 0 : 1)
        .task(id: working) {
            waited = false
            guard working, (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
            waited = true
        }
    }

    private var column: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                mark
                    .frame(minHeight: FMetrics.emptyMark)
                    .padding(.bottom, 12)
                    .accessibilityHidden(true)
                Text(title)
                    .textFont(FMetrics.emptyTitle, weight: .semibold)
                    .foregroundStyle(FStyle.fg(scheme))
                    // One step under the largest size, so that a long word is not cut in two.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility4)
                    .accessibilityAddTraits(.isHeader)
                if let message, !message.isEmpty {
                    Text(message)
                        .textFont(FMetrics.emptyMessage)
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .padding(.top, 4)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            if let action {
                FEmptyAction(action.0, prominent: prominent, action: action.1)
                    .padding(.top, 20)
            }
        }
        .frame(maxWidth: typeSize.isAccessibilitySize ? 480 : 300)
        .padding(.horizontal, typeSize.isAccessibilitySize ? 8 : 24)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var mark: some View {
        if working {
            ProgressView()
        } else {
            Image(systemName: systemImage)
                .glyphFont(FMetrics.emptyMark, weight: .regular)
                .foregroundStyle(FStyle.fgMuted(scheme))
        }
    }
}

/// The one button of an empty state: a capsule at one line, a rounded box when a large text wraps.
public struct FEmptyAction: View {
    let title: String
    let prominent: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    public init(_ title: String, prominent: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.prominent = prominent
        self.action = action
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: FMetrics.emptyAction / 2, style: .circular)
        Button(action: action) {
            Text(title)
                .textFont(FMetrics.emptyMessage, weight: .semibold)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 18)
                .padding(.vertical, 4)
                .frame(minHeight: FMetrics.emptyAction)
                .foregroundStyle(prominent ? FStyle.onAccent(scheme) : FStyle.fg(scheme))
                .background(shape.fill(prominent ? FStyle.accent(scheme) : FStyle.fg(scheme).opacity(scheme == .dark ? 0.12 : 0.07)))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Inline error

/// Error on one line: warning mark, message, an optional detail opened on demand, optional Retry.
/// With a `HumanError`: title, one-line cause, Retry button and "Details" ([THR-2]).
public struct FInlineError: View {
    let message: String
    let cause: String?
    let detail: String?
    let retry: (() -> Void)?

    public init(_ message: String, detail: String? = nil, retry: (() -> Void)? = nil) {
        self.message = message
        self.cause = nil
        self.detail = detail
        self.retry = retry
    }

    /// Title, cause and raw details of a daemon error (`HumanErrors.describe`).
    public init(_ error: HumanError, retry: (() -> Void)? = nil) {
        self.message = error.title
        self.cause = error.cause
        self.detail = error.details
        self.retry = retry
    }

    public var body: some View {
        if let cause {
            FErrorBlock(title: message, cause: cause, details: detail, retry: retry)
        } else {
            FInlineErrorBody(message: message, detail: detail, retry: retry)
        }
    }
}

private struct FInlineErrorBody: View {
    let message: String
    let detail: String?
    let retry: (() -> Void)?
    @State private var open = false

    private var hasDetail: Bool { !(detail ?? "").isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(FTone.danger.color)
                    .imageScale(.small)
                    .accessibilityHidden(true)
                Text(message)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                if hasDetail {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { open.toggle() }
                    } label: {
                        Image(systemName: "chevron.right")
                            .imageScale(.small)
                            .rotationEffect(.degrees(open ? 90 : 0))
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(open ? "Hide details" : "Show details")
                }
                Spacer(minLength: 4)
                if let retry {
                    FErrorRetryButton(action: retry)
                        .accessibilityLabel("Retry now")
                }
            }
            if open, let detail {
                FErrorDetailsBox(detail)
                    .transition(.opacity)
            }
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Section header

/// Title of a group of rows: sentence case, secondary, with an optional one-line footer under it.
public struct FSectionHeader: View {
    let title: String
    let footer: String?

    public init(_ title: String, footer: String? = nil) {
        self.title = title
        self.footer = footer
    }

    /// Font of a group title, also used by the Mac and iOS settings sections.
    public static let titleFont = TextFont(FMetrics.headerSize, weight: .semibold)
    /// Font of the footer line.
    public static let footerFont = TextFont(FMetrics.headerSize - 1)

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .textFont(Self.titleFont)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            if let footer, !footer.isEmpty {
                Text(footer)
                    .textFont(Self.footerFont)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, FMetrics.hPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Group background

private struct FGroupBackground: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let fill: Color?

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: FMetrics.cornerRadius, style: .continuous)
        content
            .background(fill ?? Color.primary.opacity(scheme == .dark ? 0.05 : 0.035), in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(scheme == .dark ? 0.07 : 0.06), lineWidth: 0.5))
    }
}

public extension View {
    /// Rounded group behind settings rows. Default fill: a light veil of the text color, right on
    /// any theme and in light and dark.
    func fGroupBackground(fill: Color? = nil) -> some View { modifier(FGroupBackground(fill: fill)) }

    /// Padding above and below the lines of a settings row, and its minimum height. A minimum height
    /// alone lets the row shrink down to it when the page has less to give, and two lines then touch
    /// the edges: the row keeps the height of its lines.
    func fRowHeight() -> some View {
        padding(.vertical, FMetrics.rowVPadding)
            .frame(minHeight: FMetrics.rowMinHeight)
            .fixedSize(horizontal: false, vertical: true)
    }
}
