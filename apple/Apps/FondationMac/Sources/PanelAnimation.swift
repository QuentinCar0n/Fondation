import SwiftUI

/// Settings > Appearance > Panel animations: how long the sidebar and the right panel take to
/// slide in and out. 0 ms (the default) keeps them instant.
enum PanelAnimation {
    static func curve(ms: Int) -> Animation? {
        ms <= 0 ? nil : .easeOut(duration: Double(min(ms, 500)) / 1000)
    }
}
