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
            .background(MStyle.screen)
            .environment(\.colorScheme, .dark)
        write(hero, to: dir.appendingPathComponent("ios-new-chat-hero-dark.png"))
        let brand = VStack(alignment: .leading, spacing: 32) {
            MobileScreensBrandMark()
            MobileScreensBrandMark(compact: true)
        }
        .padding(24)
        .frame(width: 393, alignment: .leading)
        .background(MStyle.screen)
        .environment(\.colorScheme, .dark)
        write(brand, to: dir.appendingPathComponent("ios-brandmark-catalog-dark.png"))
        // Every connection capsule state, dark and light (the light set checks the shared FondationKit
        // capsule that the Mac also draws).
        for scheme in [ColorScheme.dark, .light] {
            let states = VStack(spacing: 16) {
                StatusCapsule(tone: .progress, title: "Mac is reconnecting…", actionTitle: "Retry", action: {})
                StatusCapsule(tone: .progress, title: "Connecting to Mac…", actionTitle: "Retry", action: {})
                StatusCapsule(tone: .progress, title: "Reconnecting…", detail: "0:12", actionTitle: "Retry", action: {})
                StatusCapsule(tone: .failure, title: "Can't connect to Mac", detail: "Connection refused",
                              actionTitle: "Retry", action: {})
                StatusCapsule(tone: .success, title: "Connected to Mac")
                HStack(spacing: 8) {
                    MobileConnectionPill(phase: .reconnecting)
                    MobileConnectionPill(phase: .unavailable)
                }
            }
            .padding(24)
            .frame(width: 393)
            .background(scheme == .dark ? MStyle.screen : FStyle.canvas(.light))
            .environment(\.colorScheme, scheme)
            write(states, to: dir.appendingPathComponent("ios-status-capsules-\(scheme == .dark ? "dark" : "light").png"))
        }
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
