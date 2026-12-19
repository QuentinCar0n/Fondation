import FondationWidgetCore
import SwiftUI
import UIKit

// Visual system of custom widgets: 12 curated themes (light and dark), the type scale per family, and
// textures. Themes give a gradient ground, an ink, a tint and the colors derived from them (`ink2` for
// details, `surface` for tracks and chips, `onTint` for text on the tint). Spacing in templates stays on a
// 4 pt grid; the system adds the widget's own margins.

struct CWTheme {
    let light: [UInt32]
    let dark: [UInt32]
    let inkLight: UInt32
    let inkDark: UInt32
    let tintLight: UInt32
    let tintDark: UInt32
    let onTintLight: UInt32
    let onTintDark: UInt32

    static let all: [String: CWTheme] = [
        "paper": .init(light: [0xFFFFFF, 0xF3F4F6], dark: [0x1F1F22, 0x141416], inkLight: 0x111214, inkDark: 0xF5F5F7,
                       tintLight: 0x2563EB, tintDark: 0x7AA7FF, onTintLight: 0xFFFFFF, onTintDark: 0x0B1730),
        "midnight": .init(light: [0x243058, 0x0E1430], dark: [0x161D3A, 0x070A18], inkLight: 0xF2F5FF, inkDark: 0xF2F5FF,
                          tintLight: 0xA7BEFF, tintDark: 0x9DB4FF, onTintLight: 0x0E1430, onTintDark: 0x070A18),
        "ocean": .init(light: [0x2A9AD6, 0x0B4F8A], dark: [0x0D5288, 0x05213D], inkLight: 0xFFFFFF, inkDark: 0xEAF7FF,
                       tintLight: 0xB8F0FF, tintDark: 0x7FD8F5, onTintLight: 0x08345C, onTintDark: 0x05213D),
        "sunset": .init(light: [0xFF9A5C, 0xE2405E], dark: [0xB93A2E, 0x5E1733], inkLight: 0xFFFFFF, inkDark: 0xFFF1E8,
                        tintLight: 0xFFF3DC, tintDark: 0xFFD6B0, onTintLight: 0xC2362F, onTintDark: 0x5E1733),
        "forest": .init(light: [0x2F6B3F, 0x173A24], dark: [0x1C3A25, 0x0B1A11], inkLight: 0xF1F8EC, inkDark: 0xE8F5E1,
                        tintLight: 0xB9F28C, tintDark: 0xA6E879, onTintLight: 0x173A24, onTintDark: 0x0B1A11),
        "lime": .init(light: [0xE4FBA8, 0xB4EC4F], dark: [0x3B5A12, 0x162505], inkLight: 0x1A2E05, inkDark: 0xEEFCCF,
                      tintLight: 0x2F4A0C, tintDark: 0xD9F99D, onTintLight: 0xEEFCCF, onTintDark: 0x162505),
        "grape": .init(light: [0x9466F7, 0x5521B5], dark: [0x5B21B6, 0x24084F], inkLight: 0xFFFFFF, inkDark: 0xF5EEFF,
                       tintLight: 0xF0E4FF, tintDark: 0xD8C2FF, onTintLight: 0x4C1D95, onTintDark: 0x24084F),
        "sand": .init(light: [0xFAF3E8, 0xEBDCC6], dark: [0x2E2620, 0x1A1512], inkLight: 0x2B2118, inkDark: 0xF3E9DC,
                      tintLight: 0xB4532A, tintDark: 0xF0A47A, onTintLight: 0xFFFFFF, onTintDark: 0x2B2118),
        "rose": .init(light: [0xFFEEF2, 0xFFCAD6], dark: [0x4D1628, 0x260A14], inkLight: 0x4A0E22, inkDark: 0xFFE8EE,
                      tintLight: 0xE11D48, tintDark: 0xFB7193, onTintLight: 0xFFFFFF, onTintDark: 0x260A14),
        "graphite": .init(light: [0x2C2C2F, 0x19191B], dark: [0x202022, 0x0E0E0F], inkLight: 0xF5F5F7, inkDark: 0xF5F5F7,
                          tintLight: 0xF28B63, tintDark: 0xF28B63, onTintLight: 0x19191B, onTintDark: 0x0E0E0F),
        "sky": .init(light: [0xD4ECFF, 0x8CCBFA], dark: [0x21406A, 0x0B1C33], inkLight: 0x0B2540, inkDark: 0xE8F3FF,
                     tintLight: 0x0B5FB0, tintDark: 0x8FCBFF, onTintLight: 0xFFFFFF, onTintDark: 0x0B1C33),
        "mint": .init(light: [0xDDFBEC, 0xA6EFCC], dark: [0x0A4F3D, 0x032920], inkLight: 0x053B2C, inkDark: 0xDDFBEC,
                      tintLight: 0x047857, tintDark: 0x6EE7B7, onTintLight: 0xFFFFFF, onTintDark: 0x032920),
    ]

    static func ui(_ v: UInt32, _ a: CGFloat = 1) -> UIColor {
        UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: a)
    }

    static func dynamic(_ light: UInt32, _ dark: UInt32, _ a: CGFloat = 1) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? ui(dark, a) : ui(light, a) }
    }

    var ink: UIColor { Self.dynamic(inkLight, inkDark) }
    var ink2: UIColor { Self.dynamic(inkLight, inkDark, 0.64) }
    var surface: UIColor { Self.dynamic(inkLight, inkDark, 0.13) }
    var tint: UIColor { Self.dynamic(tintLight, tintDark) }
    var onTint: UIColor { Self.dynamic(onTintLight, onTintDark) }

    func background(_ scheme: ColorScheme) -> LinearGradient {
        let stops = (scheme == .dark ? dark : light).map { Color(uiColor: Self.ui($0)) }
        return LinearGradient(colors: stops, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// The widget's resolved look: theme colors with `style` overrides.
struct CWLook {
    var theme: CWTheme?
    var style: [String: JSONValue]

    init(style: [String: JSONValue]) {
        self.style = style
        theme = style["theme"]?.string.flatMap { CWTheme.all[$0] }
    }

    func named(_ name: String) -> UIColor? {
        switch name {
        case "ink", "primary":
            return CWColor.uiColor(style["ink"], look: self) ?? theme?.ink ?? .label
        case "ink2", "secondary":
            if let i = CWColor.uiColor(style["ink"], look: self) { return i.withAlphaComponent(0.64) }
            return theme?.ink2 ?? .secondaryLabel
        case "tertiary":
            return (theme?.ink ?? .label).withAlphaComponent(0.42)
        case "surface", "fill":
            return theme?.surface ?? .tertiarySystemFill
        case "tint", "accent":
            return CWColor.uiColor(style["tint"], look: self) ?? theme?.tint ?? .tintColor
        case "onTint":
            return theme?.onTint ?? .white
        default:
            return nil
        }
    }

    /// Ground of the widget: `style.background`, else the theme's gradient, else the system fill.
    @ViewBuilder func ground(_ scheme: ColorScheme) -> some View {
        if let bg = style["background"], let shape = CWColor.fill(bg, look: self) {
            shape
        } else if let theme {
            Rectangle().fill(theme.background(scheme))
        } else {
            Rectangle().fill(Color(uiColor: .secondarySystemBackground))
        }
    }
}

/// Subtle texture over the ground (`style.texture`): grain, dots or lines, at very low contrast.
struct CWTexture: View {
    let kind: String
    let ink: Color

    var body: some View {
        Canvas { ctx, size in
            switch kind {
            case "dots":
                var y: CGFloat = 4
                while y < size.height {
                    var x: CGFloat = 4
                    while x < size.width {
                        ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.4, height: 1.4)), with: .color(ink.opacity(0.10)))
                        x += 8
                    }
                    y += 8
                }
            case "lines":
                var x: CGFloat = -size.height
                while x < size.width {
                    var p = Path()
                    p.move(to: CGPoint(x: x, y: size.height))
                    p.addLine(to: CGPoint(x: x + size.height, y: 0))
                    ctx.stroke(p, with: .color(ink.opacity(0.045)), lineWidth: 1)
                    x += 8
                }
            default:
                // Deterministic grain: a small linear congruential sequence, same picture each render.
                var seed: UInt32 = 0x9E37_79B9
                let count = Int(size.width * size.height / 14)
                for _ in 0..<count {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let x = CGFloat(seed % 10_000) / 10_000 * size.width
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let y = CGFloat(seed % 10_000) / 10_000 * size.height
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let a = 0.03 + Double(seed % 100) / 100 * 0.05
                    ctx.fill(Path(CGRect(x: x, y: y, width: 1, height: 1)), with: .color(ink.opacity(a)))
                }
            }
        }
        .allowsHitTesting(false)
    }
}
