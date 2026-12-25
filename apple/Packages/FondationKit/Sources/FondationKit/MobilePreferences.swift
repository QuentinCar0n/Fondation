import Foundation
import SwiftUI

/// Device settings of the iOS app (UserDefaults keys). The Settings page that writes a value and the
/// code that reads it both name the same case, so a key can no longer be written under one string and
/// read under another ("Show usage consumed" did that). `MobilePreferencesTests` checks that every
/// case has a reader outside the Settings pages, unless it is listed in `hiddenControls`.
public enum MobilePref: String, CaseIterable, Sendable {
    /// "system" | "light" | "dark", dark by default: read by every screen (`mobileColorScheme()`).
    case colorScheme = "fondation.mobile.colorScheme"
    /// Control hidden: the app ships in English only.
    case language = "fondation.mobile.language"
    /// Bool: with a hardware keyboard, Return sends and Shift-Return inserts a line break.
    case enterSends = "fondation.mobile.enterSends"
    /// Bool: working threads fold into a Working section when chats are not grouped by project.
    case workingSection = "fondation.mobile.workingSection"
    /// "repository" | "repository_path" | "separate": projects of one repository show as one in the chat
    /// list grouped by project (`ProjectGrouping`).
    case projectGrouping = "fondation.mobile.projectGrouping"
    /// JSON `MSRowLayoutModel` of the thread rows: its `hidden` lane drives what a chat row shows.
    case threadRowLayout = "fondation.mobile.threadRowLayout"
    /// "truncate" | "wrap": thread titles on one line or two.
    case titleForm = "fondation.mobile.titleForm"
    /// Double: body size of the agent's replies, 16 by default (Settings > Appearance > Text size).
    case baseFontSize = "fondation.mobile.baseFontSize"
    /// Double: terminal font size, also changed by pinching the terminal.
    case terminalFontSize = "fondation.mobile.terminal.fontSize"
    /// Bool: usage bars fill from 0 to 100 % used instead of draining the remaining allowance.
    case usageShowUsed = "fondation.mobile.usage.limitsShowUsed"
    /// Former key of "Show usage consumed" in Settings, read once by `migrate`.
    case legacyUsageShowUsed = "fondation.mobile.usageShowUsed"

    /// "system" | "rounded" | "serif": design of the app's text and of the agent's replies.
    case font = "fondation.mobile.font"
    /// "system" | "menlo": font of code in replies and of monospaced text (SF Mono or Menlo).
    case monoFont = "fondation.mobile.monoFont"
    /// Bool, on by default: TeX formulas in replies render as Unicode math (`MathText`).
    case renderMath = "fondation.mobile.renderMath"
    /// Bool and Double: code blocks in replies use `codeFontSize` instead of following Text size.
    case codeCustomSize = "fondation.mobile.codeCustomSize"
    case codeFontSize = "fondation.mobile.codeFontSize"

    /// "show-all" | "hide-successful" | "hide-all" | "zen": tool rows the thread timeline keeps (`MobileToolCalls`).
    case toolCalls = "fondation.mobile.toolCalls"
    /// Former iOS-only key of Word break, read once by `migrate`: Word break writes `SharedPrefs.wordWrap`,
    /// read by the diff panel and the code blocks of replies.
    case wordBreak = "fondation.mobile.wordBreak"

    // Controls hidden until the app can apply them (see `hiddenControls`).
    /// Bool and "icon" | "icon-name": chat rows have one height rule and an icon-only provider mark.
    case rowSameHeight = "fondation.mobile.rowSameHeight"
    case providerStyle = "fondation.mobile.providerStyle"

    public var key: String { rawValue }

    /// Settings whose control is hidden because the app has no feature to apply them yet. The stored
    /// value is kept, so showing the control again later restores the user's choice.
    public static let hiddenControls: Set<MobilePref> = [
        .language, .rowSameHeight, .providerStyle,
    ]

    /// Keys only read by `migrate`, never by a screen.
    public static let migrationOnly: Set<MobilePref> = [.legacyUsageShowUsed, .wordBreak]

    public static let defaultColorScheme = "dark"
    public static let defaultBaseFontSize = 16.0
    public static let baseFontSizeRange: ClosedRange<Double> = 11...22
    public static let defaultCodeFontSize = 13.0
    public static let codeFontSizeRange: ClosedRange<Double> = 8...20
    /// Font choices (`font`): system variants, nothing to bundle.
    public static let fonts: [(id: String, label: String, detail: String)] = [
        ("system", "System", "SF Pro"), ("rounded", "Rounded", "SF Pro Rounded"), ("serif", "Serif", "New York"),
    ]
    /// Monospace choices (`monoFont`), both shipped with iOS.
    public static let monoFonts: [(id: String, label: String, detail: String)] = [
        ("system", "System", "SF Mono"), ("menlo", "Menlo", "Menlo"),
    ]

    /// Moves values saved under former keys to their current key, once. Never overwrites a value
    /// already saved under the current key.
    public static func migrate(_ d: UserDefaults = .standard) {
        if d.object(forKey: usageShowUsed.key) == nil, let old = d.object(forKey: legacyUsageShowUsed.key) as? Bool {
            d.set(old, forKey: usageShowUsed.key)
        }
        d.removeObject(forKey: legacyUsageShowUsed.key)
        if d.object(forKey: SharedPrefs.wordWrap) == nil, let old = d.object(forKey: wordBreak.key) as? Bool {
            d.set(old, forKey: SharedPrefs.wordWrap)
        }
        d.removeObject(forKey: wordBreak.key)
        // Fonts offered before any was bundled: back to the system font.
        if let f = d.string(forKey: font.key), !fonts.contains(where: { $0.id == f }) { d.set("system", forKey: font.key) }
        if let f = d.string(forKey: monoFont.key), !monoFonts.contains(where: { $0.id == f }) { d.set("system", forKey: monoFont.key) }
    }

    /// Reply text style for the stored Font, Monospace font, Code font size and Render math.
    public static func textStyle(font: String, monoFont: String, codeCustomSize: Bool, codeFontSize: Double,
                                 renderMath: Bool) -> MarkdownTextStyle {
        let size = min(max(codeFontSize, codeFontSizeRange.lowerBound), codeFontSizeRange.upperBound)
        return MarkdownTextStyle(design: MarkdownTextStyle.Design(rawValue: font) ?? .system,
                                 monoName: monoFont == "menlo" ? "Menlo" : nil,
                                 codeSize: codeCustomSize ? CGFloat(size) : nil,
                                 renderMath: renderMath)
    }

    /// Scheme for a stored Color scheme: nil follows the device (System). An unknown value is dark,
    /// the default.
    public static func colorScheme(_ raw: String) -> ColorScheme? {
        switch raw {
        case "light": .light
        case "system": nil
        default: .dark
        }
    }

    /// Points of a message for a stored Text size, before Dynamic Type: what Settings shows.
    public static func messagePoints(baseFontSize: Double) -> Double {
        Double(ReadingMetrics.mobileMessage) * replyScale(baseFontSize: baseFontSize)
    }

    /// Scale of the agent's reply text for a stored Text size (16 pt is 1).
    public static func replyScale(baseFontSize: Double) -> Double {
        let clamped = min(max(baseFontSize, baseFontSizeRange.lowerBound), baseFontSizeRange.upperBound)
        return clamped / defaultBaseFontSize
    }
}

private struct TimelineReplyScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    /// iOS: scale of the agent's reply text, from Settings > Appearance > Text size (`MobilePref.baseFontSize`).
    public var timelineReplyScale: CGFloat {
        get { self[TimelineReplyScaleKey.self] }
        set { self[TimelineReplyScaleKey.self] = newValue }
    }
}
