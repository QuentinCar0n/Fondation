import SwiftUI

// [bots] Design v4 + [BOT-4]: the glass pebble mascot is the face of every bot, and only of bots
// (projects and agent chats keep a neutral icon). Behind it sits one of eight distinct tints picked
// from the bot's id, and the emoji the user picked sits in a small badge at the bottom right. The
// same face everywhere: sidebar, bot page, Today, approval card, iPhone strip. The image is
// `BotMascot` in each app's asset catalog.

/// The eight tints behind the mascot: OKLCH L 0.42, C 0.09, hues 45 degrees apart, so they share a
/// lightness (the pebble reads on each, in light and dark mode) and differ by hue.
public enum BotTint: Int, CaseIterable, Sendable {
    case clay, sand, moss, pine, teal, slate, plum, rose

    public var name: String { String(describing: self) }

    // Old v4 names, kept so callers still compile.
    public static let sage = BotTint.pine
    public static let mist = BotTint.teal
    public static let stone = BotTint.sand
    public static let ink = BotTint.slate

    /// OKLCH hue in degrees.
    public var hue: Double { 25 + Double(rawValue) * 45 }

    /// sRGB of oklch(0.42 0.09 hue).
    public var hex: UInt32 {
        switch self {
        case .clay: 0x773733
        case .sand: 0x6C4302
        case .moss: 0x4C520A
        case .pine: 0x0C5C3C
        case .teal: 0x005A64
        case .slate: 0x214F7C
        case .plum: 0x514279
        case .rose: 0x6D385C
        }
    }

    public var color: Color {
        Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    /// Stable pick from the bot id (FNV-1a over its UTF-8 bytes): the same bot keeps its tint on
    /// every device and every launch.
    public static func of(botId: String) -> BotTint {
        var h: UInt32 = 2_166_136_261
        for b in botId.utf8 {
            h ^= UInt32(b)
            h = h &* 16_777_619
        }
        return BotTint(rawValue: Int(h % UInt32(allCases.count))) ?? .slate
    }
}

/// The emoji badge of a bot's face.
public enum BotFace {
    /// Smallest avatar that draws the emoji badge.
    public static let badgeMinSize: CGFloat = 22
    /// Badge diameter as a share of the avatar's.
    public static let badgeRatio: CGFloat = 0.4

    /// The emoji to draw from the bot's `avatar` string: one emoji grapheme, else nil (a letter
    /// such as "S", a word such as "robot", digits or an empty string draw no badge).
    public static func emoji(_ avatar: String) -> String? {
        let t = avatar.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count == 1, let c = t.first else { return nil }
        let scalars = c.unicodeScalars
        let isEmoji = scalars.contains { $0.properties.isEmojiPresentation }
            || (scalars.contains { $0.value == 0xFE0F } && scalars.contains { $0.properties.isEmoji && $0.value > 0x7F })
            || (scalars.count > 1 && scalars.first.map { $0.properties.isEmoji && $0.value > 0x7F } == true)
        return isEmoji ? t : nil
    }

    /// Badge diameter for an avatar of `size`, or nil when it is too small for one.
    public static func badgeSize(avatar size: CGFloat) -> CGFloat? {
        size >= badgeMinSize ? (size * badgeRatio).rounded() : nil
    }

    /// "🦊 Ops" for a title line (notifications), or the name alone without an emoji.
    public static func titled(_ bot: Bot) -> String {
        emoji(bot.avatar).map { "\($0) \(bot.name)" } ?? bot.name
    }
}

/// Colors of the bot screens: monochrome, with amber only for "Needs you".
public enum BotStyle {
    /// The "Needs you" dot, word and ring: the single FStatus amber.
    public static var amber: Color { FStatus.needsYouColor }
    /// Name of the mascot image in the app's asset catalog.
    public static let mascotAsset = "BotMascot"
}

/// A bot's face: the mascot on its tint, in a circle, with the chosen emoji in a badge at the bottom
/// right from 22 pt. `needsYou` adds the amber ring.
public struct BotAvatar: View {
    let botId: String
    let emoji: String?
    let size: CGFloat
    let needsYou: Bool
    /// Color between the face and the ring (the screen behind the avatar).
    let ringGap: Color

    public init(bot: Bot, size: CGFloat, needsYou: Bool = false, ringGap: Color = .clear) {
        self.init(botId: bot.id, avatar: bot.avatar, size: size, needsYou: needsYou, ringGap: ringGap)
    }

    /// - avatar: the bot's `avatar` string; its emoji is drawn in the badge.
    public init(botId: String, avatar: String = "", size: CGFloat, needsYou: Bool = false, ringGap: Color = .clear) {
        self.botId = botId
        self.emoji = BotFace.emoji(avatar)
        self.size = size
        self.needsYou = needsYou
        self.ringGap = ringGap
    }

    public var body: some View {
        ZStack {
            Circle().fill(BotTint.of(botId: botId).color)
            Image(BotStyle.mascotAsset)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .scaleEffect(1.22)
                .frame(width: size, height: size)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            if needsYou {
                let w = max(2, size * 0.035)
                Circle().stroke(ringGap, lineWidth: w).padding(-w * 0.5)
                Circle().stroke(BotStyle.amber, lineWidth: w).padding(-w * 1.5)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let emoji, let d = BotFace.badgeSize(avatar: size) {
                BotEmojiBadge(emoji: emoji, diameter: d)
                    .offset(x: d * 0.12, y: d * 0.12)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The emoji badge: system background, 1.5 pt contour.
struct BotEmojiBadge: View {
    let emoji: String
    let diameter: CGFloat

    private static var background: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    var body: some View {
        Text(emoji)
            .font(.system(size: diameter * 0.62))
            .minimumScaleFactor(0.5)
            .lineLimit(1)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(Self.background))
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1.5))
            // Decoration: the bot's name says who it is (the audit read the glyph as clipped text).
            .accessibilityHidden(true)
    }
}

/// Moving highlight over a "Working" word or the current action, as in the mockup.
public struct BotShimmer: ViewModifier {
    let active: Bool
    @State private var phase: CGFloat = -1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(active: Bool) { self.active = active }

    public func body(content: Content) -> some View {
        if active && !reduceMotion {
            content
                .overlay {
                    GeometryReader { geo in
                        LinearGradient(colors: [.clear, .white.opacity(0.9), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: geo.size.width * 0.6)
                            .offset(x: phase * geo.size.width * 1.3)
                    }
                    .mask(content)
                    .allowsHitTesting(false)
                }
                .onAppear {
                    phase = -0.6
                    withAnimation(.linear(duration: 2.2).repeatForever(autoreverses: false)) { phase = 1.1 }
                }
        } else {
            content
        }
    }
}

public extension View {
    /// Shimmer while `active` (the bot works); still under Reduce Motion.
    func botShimmer(_ active: Bool) -> some View { modifier(BotShimmer(active: active)) }
}
