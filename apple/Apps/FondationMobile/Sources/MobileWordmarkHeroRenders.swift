import FondationKit
import SwiftUI
import UIKit

#if DEBUG
/// Design check, not a user feature: with the launch argument `-FONDATION_RENDER_WORDMARK_HERO 1` the app
/// draws the new chat hero and the brand mark catalog into PNG files under Documents/wordmark-hero,
/// then quits. No daemon, no account.
@MainActor
enum MobileWordmarkHeroRenders {
    static func runIfRequested() {
        guard UserDefaults.standard.string(forKey: "FONDATION_RENDER_WORDMARK_HERO") != nil,
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let dir = docs.appendingPathComponent("wordmark-hero", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The phone app is dark only (.preferredColorScheme(.dark) on the root).
        let hero = MobileNewChatHero(still: true)
            .frame(width: 393, height: 420)
            .background(T3M.screen)
            .environment(\.colorScheme, .dark)
        write(hero, to: dir.appendingPathComponent("ios-new-chat-hero-dark.png"))
        let brand = VStack(alignment: .leading, spacing: 32) {
            MobileScreensBrandMark()
            MobileScreensBrandMark(compact: true)
        }
        .padding(24)
        .frame(width: 393, alignment: .leading)
        .background(T3M.screen)
        .environment(\.colorScheme, .dark)
        write(brand, to: dir.appendingPathComponent("ios-brandmark-catalog-dark.png"))
        print("wordmark hero renders written to \(dir.path)")
        exit(0)
    }

    private static func write(_ view: some View, to url: URL) {
        let r = ImageRenderer(content: view)
        r.scale = 3
        if let data = r.uiImage?.pngData() { try? data.write(to: url) }
    }
}
#endif
