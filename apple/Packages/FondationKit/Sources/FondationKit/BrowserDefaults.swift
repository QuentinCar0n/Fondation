import Foundation
import CoreGraphics

/// Mac Settings > Browser > Advanced and Recordings: what a new browser tab starts with. iOS has
/// none of these keys, so its tabs keep the built-in defaults.
public enum BrowserDefaults {
    public static let viewportKey = "pref.browser.defaultViewport"
    public static let viewportWKey = "pref.browser.defaultViewportW"
    public static let viewportHKey = "pref.browser.defaultViewportH"
    public static let zoomKey = "pref.browser.defaultZoom"
    public static let appearanceKey = "pref.browser.defaultAppearance"
    public static let recordingFpsKey = "pref.browser.recordingFps"

    /// Device toolbar size of a new tab, nil when the page fills the panel ("fill", the default).
    /// "Responsive" and the standard sizes all start at the saved width and height.
    public static func viewport(_ d: UserDefaults = .standard) -> CGSize? {
        let v = d.string(forKey: viewportKey) ?? "fill"
        guard v != "fill" else { return nil }
        func side(_ k: String, _ fallback: Int) -> CGFloat {
            CGFloat(max(50, min(d.object(forKey: k) as? Int ?? fallback, 4000)))
        }
        return CGSize(width: side(viewportWKey, 1280), height: side(viewportHKey, 800))
    }

    /// Page zoom of a new tab, in the browser's own 30...300 % range.
    public static func zoom(_ d: UserDefaults = .standard) -> CGFloat {
        let z = Double(d.string(forKey: zoomKey) ?? "1") ?? 1
        return CGFloat(max(0.3, min(z, 3)))
    }

    /// Whether pages are told to prefer dark: "system" (the default) follows the app's theme.
    public static func dark(app: Bool, _ d: UserDefaults = .standard) -> Bool {
        switch d.string(forKey: appearanceKey) {
        case "light": false
        case "dark": true
        default: app
        }
    }

    /// Maximum frame rate of a browser recording ("30" by default, or "60").
    public static func recordingFps(_ d: UserDefaults = .standard) -> Double {
        d.string(forKey: recordingFpsKey) == "60" ? 60 : 30
    }
}
