import SwiftUI
#if os(iOS)
import UIKit
#endif

/// How the Markdown view draws a reply: body font design, monospace font, code block size and math.
/// iOS sets it from Settings > Appearance (`MobilePref.textStyle`); the Mac keeps `.standard`.
public struct MarkdownTextStyle: Hashable, Sendable {
    public enum Design: String, Sendable, CaseIterable {
        case system, rounded, serif
    }

    /// Body text design (SF Pro, SF Pro Rounded, New York).
    public var design: Design
    /// Monospace font name for code, nil for SF Mono.
    public var monoName: String?
    /// Code block size in points, nil for the size that follows the body text.
    public var codeSize: CGFloat?
    /// TeX formulas (`$…$`, `\(…\)`, `$$…$$`, `\[…\]`) drawn as Unicode math (`MathText`).
    public var renderMath: Bool

    public init(design: Design = .system, monoName: String? = nil, codeSize: CGFloat? = nil, renderMath: Bool = false) {
        self.design = design
        self.monoName = monoName
        self.codeSize = codeSize
        self.renderMath = renderMath
    }

    public static let standard = MarkdownTextStyle()

    /// Part of the text caches' keys.
    var cacheKey: String {
        "\(design.rawValue)|\(monoName ?? "")|\(codeSize.map { "\($0)" } ?? "")|\(renderMath ? 1 : 0)"
    }

    public var fontDesign: Font.Design {
        switch design {
        case .system: .default
        case .rounded: .rounded
        case .serif: .serif
        }
    }

    /// Body text font.
    public func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: fontDesign)
    }

    /// Monospace font for code.
    public func monoFont(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        guard let monoName else { return .system(size: size, weight: weight, design: .monospaced) }
        return .custom(monoName, fixedSize: size).weight(weight)
    }

    /// Text with its inline math rendered when `renderMath` is on.
    func inline(_ s: String) -> String { renderMath ? MathText.inlineMarkdown(s) : s }

    #if os(iOS)
    func uiFont(size: CGFloat, weight: UIFont.Weight = .regular) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        let d: UIFontDescriptor.SystemDesign
        switch design {
        case .system: return base
        case .rounded: d = .rounded
        case .serif: d = .serif
        }
        guard let desc = base.fontDescriptor.withDesign(d) else { return base }
        return UIFont(descriptor: desc, size: size)
    }

    func uiMonoFont(size: CGFloat, weight: UIFont.Weight = .regular) -> UIFont {
        if let monoName, let f = UIFont(name: monoName, size: size) { return f }
        return UIFont.monospacedSystemFont(ofSize: size, weight: weight)
    }
    #endif
}

private struct MarkdownTextStyleKey: EnvironmentKey {
    static let defaultValue = MarkdownTextStyle.standard
}

extension EnvironmentValues {
    /// Style of the Markdown view's text (`MarkdownTextStyle`).
    public var markdownTextStyle: MarkdownTextStyle {
        get { self[MarkdownTextStyleKey.self] }
        set { self[MarkdownTextStyleKey.self] = newValue }
    }
}
