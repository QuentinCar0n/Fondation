import FondationKit
import SwiftUI
import UIKit

// MARK: - Type

extension Font {
    /// A size that follows the person's text size (Dynamic Type), for the few places that need a font
    /// value: a run inside a `Text`, UIKit. Everywhere else, use `.textFont(_:)` (FondationKit), which
    /// also follows a `.dynamicTypeSize(...)` limit.
    /// Without a design, the text takes the Font setting (`.fontDesign` set at the root, MobileTextStyle);
    /// `.monospaced` takes the Monospace font setting.
    static func scaled(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design? = nil) -> Font {
        let grown = ScaledSize.of(size)
        if design == .monospaced, let mono = MobileTextStyle.monoName {
            return .custom(mono, fixedSize: grown).weight(weight)
        }
        return .system(size: grown, weight: weight, design: design)
    }
}

/// The growth of `Font.scaled` and `.textFont`, for what must follow the text: row heights, measured titles.
enum ScaledSize {
    static func of(_ size: CGFloat) -> CGFloat { TextGrowth.points(size) }
}

// MARK: - Corners

/// Corner radii of the app's surfaces. A card is concentric with the 30 pt app icon placed 11 pt
/// from its edge (8 + 11 = 19, see MSMetrics); an element inside a card keeps 8.
enum MSRadius {
    static let card: CGFloat = 19
    static let inner: CGFloat = 8
}

// MARK: - Dates

/// The exact moment a limit comes back, so a countdown never stands alone: "10:02" today,
/// "Tue 10:02" this week, "Dec 18, 10:02" further out.
enum MobileDateText {
    static func exact(_ date: Date, now: Date = Date()) -> String {
        if Calendar.current.isDate(date, inSameDayAs: now) { return date.formatted(.dateTime.hour().minute()) }
        if date.timeIntervalSince(now) < 6 * 86400 { return date.formatted(.dateTime.weekday(.abbreviated).hour().minute()) }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    static func exact(ms: Int64, now: Date = Date()) -> String {
        exact(Date(timeIntervalSince1970: Double(ms) / 1000), now: now)
    }
}

/// The symbol of a button without a background: follows the text size and stops before it passes the
/// width of the button (#21). The whole box answers to a touch, 44 pt high.
struct MobileButtonSymbol: View {
    let name: String
    var width: CGFloat = 44

    var body: some View {
        Image(systemName: name)
            .glyphFont(.body)
            .frame(width: width, height: 44)
            .contentShape(Rectangle())
    }
}
