import SwiftUI
import UIKit

// MARK: - Type

extension Font {
    /// The app's fixed sizes, scaled with the user's text size (Dynamic Type). At the default size it
    /// is exactly `size`; larger settings grow it up to 1.4×, which the fixed-height rows still hold.
    static func scaled(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default,
                       relativeTo style: UIFont.TextStyle = .body) -> Font {
        let grown = UIFontMetrics(forTextStyle: style).scaledValue(for: size)
        return .system(size: min(max(grown, size * 0.9), size * 1.4), weight: weight, design: design)
    }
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
