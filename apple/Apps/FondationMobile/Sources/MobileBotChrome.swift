import FondationKit
import SwiftUI

// [bots] Set by the bot page on its embedded thread view: the conversation reads as a chat with the
// bot (its name in the composer, its face on an empty thread) and drops the coding chrome a bot does
// not use (model chip, devices pill). Nil everywhere else.

struct MobileBotChrome: Equatable {
    let name: String
    let avatar: String
    /// The bot's id, for its mascot tint (design v4).
    var id: String = ""
}

private struct MobileBotChromeKey: EnvironmentKey {
    static let defaultValue: MobileBotChrome? = nil
}

extension EnvironmentValues {
    var mobileBotChrome: MobileBotChrome? {
        get { self[MobileBotChromeKey.self] }
        set { self[MobileBotChromeKey.self] = newValue }
    }
}

/// Empty home thread of a bot: its face, its name, one line on what to do.
struct MobileBotEmptyThread: View {
    let bot: MobileBotChrome
    let working: Bool

    var body: some View {
        VStack(spacing: 14) {
            BotAvatar(botId: bot.id, avatar: bot.avatar, size: 64)
            Text(bot.name)
                .font(.scaled(30, weight: .semibold, design: .serif))
                .foregroundStyle(MStyle.fg)
            Text(working ? "Getting ready…" : "Tell \(bot.name) what to do. It works on your Mac and asks before anything sensitive.")
                .font(.scaled(15))
                .foregroundStyle(MStyle.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 290)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 120)
        .padding(.bottom, 24)
        .accessibilityElement(children: .combine)
    }
}
