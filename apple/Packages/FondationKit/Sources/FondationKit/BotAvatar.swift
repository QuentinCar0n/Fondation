import SwiftUI

// [bots] Design v4: the glass pebble mascot is the face of every bot, and only of bots (projects and
// agent chats keep a neutral icon). Behind it sits a muted dark tint picked from the bot's id, the
// same in the Chats strip, the thread header and the Mac. The emoji the user picked stays in the
// model but is not drawn. The image is `BotMascot` in each app's asset catalog.

/// The eight muted tints behind the mascot.
public enum BotTint: Int, CaseIterable, Sendable {
    case sage, slate, sand, clay, mist, plum, stone, ink

    public var name: String { String(describing: self) }

    /// Dark and muted, so the pebble reads on it in light and dark mode.
    public var hex: UInt32 {
        switch self {
        case .sage: 0x2E3B33
        case .slate: 0x283240
        case .sand: 0x3D3527
        case .clay: 0x3F2B25
        case .mist: 0x2B3739
        case .plum: 0x33263A
        case .stone: 0x34312C
        case .ink: 0x1C2233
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

/// Colors of the bot screens: monochrome, with amber only for "Needs you".
public enum BotStyle {
    /// The "Needs you" dot, word and ring.
    public static let amber = Color(red: 0xD9 / 255.0, green: 0xA4 / 255.0, blue: 0x41 / 255.0)
    /// Name of the mascot image in the app's asset catalog.
    public static let mascotAsset = "BotMascot"
}

/// A bot's face: the mascot on its tint, in a circle. `needsYou` adds the amber ring.
public struct BotAvatar: View {
    let botId: String
    let size: CGFloat
    let needsYou: Bool
    /// Color between the face and the ring (the screen behind the avatar).
    let ringGap: Color

    public init(bot: Bot, size: CGFloat, needsYou: Bool = false, ringGap: Color = .clear) {
        self.init(botId: bot.id, size: size, needsYou: needsYou, ringGap: ringGap)
    }

    public init(botId: String, size: CGFloat, needsYou: Bool = false, ringGap: Color = .clear) {
        self.botId = botId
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
