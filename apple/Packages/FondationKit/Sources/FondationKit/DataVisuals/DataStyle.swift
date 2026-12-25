import SwiftUI

// Type, metrics and motion of the data visuals. Contract: docs/design/2026-12-19-data-visual-language.md.

/// Type roles. Numbers are SF Pro Rounded with tabular digits, so a changing value never jitters;
/// words are SF Pro. Every role follows the person's text size (Dynamic Type, or Text size on the Mac).
public enum DataType {
    /// The hero number of a screen (today's steps, a bot's runs today).
    public static let hero = TextFont.style(.largeTitle, weight: .bold, design: .rounded).monospacedDigit()
    /// The number of a tile or a card.
    public static let number = TextFont.style(.title2, weight: .semibold, design: .rounded).monospacedDigit()
    /// A number inside a dense row or a stat cell.
    public static let smallNumber = TextFont.style(.body, weight: .semibold, design: .rounded).monospacedDigit()
    /// The unit after a number ("steps", "bpm", "runs").
    public static let unit = TextFont.style(.subheadline, weight: .semibold, design: .rounded)
    /// The title of a card header, in the category ink.
    public static let cardTitle = TextFont.style(.subheadline, weight: .semibold)
    /// A highlight sentence ("You slept 40 min more than usual.").
    public static let sentence = TextFont.style(.title3, weight: .semibold)
    /// Section titles above a group of cards.
    public static let section = TextFont.style(.title3, weight: .bold)
    /// Captions, timestamps, deltas, axis labels.
    public static let caption = TextFont.style(.footnote).monospacedDigit()
    public static let captionStrong = TextFont.style(.footnote, weight: .semibold).monospacedDigit()
    /// Body text of an about block or an empty state.
    public static let body = TextFont.style(.body)

    /// Page titles: SF Pro, serif under the warm theme when its serif option is on.
    public static var pageTitle: TextFont {
        let store = FondationThemeStore.shared
        let serif = store.theme == .claude && store.claudeSerif
        return .style(.largeTitle, weight: serif ? .semibold : .bold, design: serif ? .serif : .default)
    }
}

/// Sizes on the 4 pt grid. iOS cards are rounder and roomier than Mac cards.
public enum DataMetrics {
    #if os(macOS)
    public static let cardRadius: CGFloat = 12
    public static let cardPadding: CGFloat = 16
    public static let gridSpacing: CGFloat = 12
    public static let pageMargin: CGFloat = 28
    public static let sectionSpacing: CGFloat = 28
    #else
    public static let cardRadius: CGFloat = 16
    public static let cardPadding: CGFloat = 16
    public static let gridSpacing: CGFloat = 12
    public static let pageMargin: CGFloat = 16
    public static let sectionSpacing: CGFloat = 28
    #endif
    /// Inset wells and stat cells inside a card.
    public static let insetRadius: CGFloat = 10
    /// The smallest hit target (HIG): 44 pt on iOS. The Mac uses 28 pt rows.
    #if os(macOS)
    public static let minTarget: CGFloat = 28
    #else
    public static let minTarget: CGFloat = 44
    #endif
    /// The widest a data page grows before it centres (readable charts on big windows).
    public static let maxContentWidth: CGFloat = 1040
}

/// Motion. Every animation is off with Reduce Motion (the value is shown at once), and in stills.
public enum DataMotion {
    /// Ring and arc fill on appear.
    public static let fill = Animation.spring(response: 0.9, dampingFraction: 0.86)
    /// Numbers counting up on appear.
    public static let count = Animation.easeOut(duration: 0.8)
    /// Range and selection changes in charts.
    public static let change = Animation.snappy(duration: 0.28)
    /// A stagger step between cards appearing.
    public static let stagger: Double = 0.05

    /// The animation, or none with Reduce Motion.
    public static func or(_ animation: Animation, reduce: Bool) -> Animation? { reduce ? nil : animation }
}

/// Stills (ImageRenderer captures) draw the final state: no appear animation.
private struct DataStillKey: EnvironmentKey { static let defaultValue = false }

public extension EnvironmentValues {
    /// True while rendering a still: rings and numbers show their final value at once.
    var dataStill: Bool {
        get { self[DataStillKey.self] }
        set { self[DataStillKey.self] = newValue }
    }
}

/// Animates a 0...1 "appeared" amount once. Views read `DataAppear.shown(...)`, which is 1 at once
/// with Reduce Motion or in a still (ImageRenderer never runs `onAppear` animations).
struct DataAppear: ViewModifier {
    @Binding var amount: Double
    let animation: Animation
    var delay: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dataStill) private var still

    func body(content: Content) -> some View {
        content.onAppear {
            guard amount < 1, !reduceMotion, !still else { return }
            withAnimation(animation.delay(delay)) { amount = 1 }
        }
    }

    static func shown(_ amount: Double, reduceMotion: Bool, still: Bool) -> Double {
        reduceMotion || still ? 1 : amount
    }
}
