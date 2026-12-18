import Foundation
import Testing
@testable import FondationKit

/// [BOT-4] A bot's face: distinct tints, the chosen emoji drawn in a badge.
@MainActor
struct BotAvatarTests {
    @Test func tintsAreEvenlySpacedHues() {
        let hues = BotTint.allCases.map(\.hue)
        #expect(hues == [25, 70, 115, 160, 205, 250, 295, 340])
        #expect(Set(BotTint.allCases.map(\.hex)).count == 8)
    }

    @Test func tintsShareALightness() {
        // Relative luminance stays in a narrow band, so no tint is much darker than another.
        func lum(_ hex: UInt32) -> Double {
            func lin(_ v: UInt32) -> Double {
                let c = Double(v) / 255
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * lin((hex >> 16) & 0xFF) + 0.7152 * lin((hex >> 8) & 0xFF) + 0.0722 * lin(hex & 0xFF)
        }
        let l = BotTint.allCases.map { lum($0.hex) }
        #expect(l.max()! - l.min()! < 0.05)
    }

    @Test func tintIsDeterministicAndUsesEveryCase() {
        #expect(BotTint.of(botId: "bot_ops") == BotTint.of(botId: "bot_ops"))
        let used = Set((0..<200).map { BotTint.of(botId: "bot_\($0)") })
        #expect(used.count == 8)
        // Pinned values: a change of hash would repaint every bot.
        #expect(BotTint.of(botId: "") == .slate)
        #expect(BotTint.of(botId: "a") == .teal)
    }

    @Test func emojiIsDrawnOnlyForOneEmoji() {
        #expect(BotFace.emoji("🦊") == "🦊")
        #expect(BotFace.emoji(" 🤖 ") == "🤖")
        #expect(BotFace.emoji("👩‍💻") == "👩‍💻")
        #expect(BotFace.emoji("🇫🇷") == "🇫🇷")
        #expect(BotFace.emoji("☺️") == "☺️")
        #expect(BotFace.emoji("") == nil)
        #expect(BotFace.emoji("S") == nil)
        #expect(BotFace.emoji("robot") == nil)
        #expect(BotFace.emoji("1") == nil)
        #expect(BotFace.emoji("🦊🤖") == nil)
    }

    @Test func badgeFromTwentyTwoPoints() {
        #expect(BotFace.badgeSize(avatar: 20) == nil)
        #expect(BotFace.badgeSize(avatar: 22) == 9)
        #expect(BotFace.badgeSize(avatar: 52) == 21)
    }

    @Test func titledPrefixesTheEmoji() throws {
        let fox = try BotDesignV4Tests.bot(name: "Ops")
        var withEmoji = fox
        withEmoji.avatar = "🦊"
        #expect(BotFace.titled(withEmoji) == "🦊 Ops")
        var letter = fox
        letter.avatar = "O"
        #expect(BotFace.titled(letter) == "Ops")
    }
}
