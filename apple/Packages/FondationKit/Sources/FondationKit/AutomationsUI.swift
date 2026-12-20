import SwiftUI

// Small SwiftUI pieces shared by the Mac and iOS Automations screens: the template glyph on its
// gradient, status tags and the pink review badge (approved mockup).

public enum AutomationColors {
    /// The mockup's accent (#db2777): review badges, the night pill, the selected tab.
    public static let pink = Color(red: 0.859, green: 0.153, blue: 0.467)
    public static let pinkSoft = Color(red: 0.976, green: 0.659, blue: 0.831)
    public static let ok = Color(red: 0.133, green: 0.773, blue: 0.369)
    public static let warn = Color(red: 0.961, green: 0.620, blue: 0.043)
    public static let bad = Color(red: 0.937, green: 0.267, blue: 0.267)

    /// "#1e3a8a" -> Color; gray on a malformed value.
    public static func hex(_ s: String) -> Color {
        let h = s.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return .gray }
        return FStyle.hex(v)
    }

    public static func status(_ s: AutomationItemStatus) -> (label: String, color: Color) {
        switch s {
        case .fixed: ("Fixed", ok)
        case .failed: ("Failed", bad)
        case .blocked: ("Blocked", warn)
        case .skipped: ("Skipped", .gray)
        case .running: ("Running", Color(red: 0.376, green: 0.647, blue: 0.980))
        case .queued: ("Queued", .gray)
        case .unknown: ("Unknown", .gray)
        }
    }
}

/// The template glyph on its gradient tile (sidebar row, page header, gallery card).
public struct AutomationGlyph: View {
    let glyph: String
    let tint: [String]
    var size: CGFloat
    var dimmed: Bool

    public init(glyph: String, tint: [String], size: CGFloat = 20, dimmed: Bool = false) {
        self.glyph = glyph; self.tint = tint; self.size = size; self.dimmed = dimmed
    }

    public var body: some View {
        let colors = tint.isEmpty ? [Color.gray, Color.gray] : tint.map(AutomationColors.hex)
        Text(glyph)
            .font(.system(size: size * 0.55))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
            )
            .saturation(dimmed ? 0.2 : 1)
            .opacity(dimmed ? 0.7 : 1)
            .accessibilityHidden(true)
    }
}

/// Colored capsule with a status word ("Fixed", "Blocked").
public struct AutomationStatusTag: View {
    let status: AutomationItemStatus

    public init(_ status: AutomationItemStatus) { self.status = status }

    public var body: some View {
        let s = AutomationColors.status(status)
        Text(s.label)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(s.color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(s.color.opacity(0.14)))
    }
}

/// Pink count badge of items waiting for a review.
public struct AutomationReviewBadge: View {
    let count: Int

    public init(_ count: Int) { self.count = count }

    public var body: some View {
        Text("\(count)")
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(minWidth: 17, minHeight: 16)
            .background(Capsule().fill(AutomationColors.pink))
            .accessibilityLabel("\(count) waiting for your review")
    }
}

/// "🌙 Tonight 01:00 · 3 queued" pill of the page header.
public struct AutomationNightPill: View {
    let text: String
    let running: Bool

    public init(text: String, running: Bool) { self.text = text; self.running = running }

    public var body: some View {
        HStack(spacing: 6) {
            if running {
                ProgressView().controlSize(.mini)
            } else {
                Text("🌙").font(.system(size: 11))
            }
            Text(text).font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(AutomationColors.pink)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Capsule().fill(AutomationColors.pink.opacity(0.12)))
        .overlay(Capsule().strokeBorder(AutomationColors.pink.opacity(0.35), lineWidth: 1))
    }
}

/// The seven steps of the nightly fixer, as on the mockup's pipeline strip.
public enum AutomationPipeline {
    public static let steps: [(symbol: String, title: String)] = [
        ("dot.radiowaves.left.and.right", "Watch issues"),
        ("arrow.triangle.branch", "Worktree"),
        ("sparkles", "Fix"),
        ("checkmark.circle", "Tests"),
        ("photo.on.rectangle", "Screens + diagram"),
        ("doc.richtext", "PDF"),
        ("arrow.up.doc", "Draft PR"),
    ]
}
