#if DEBUG
import AppKit
import FondationKit

extension FondationMacApp {
    /// Design-check renders, inert without their variable. They draw offscreen, may spin the run
    /// loop, then quit. They run once launching has finished: an App or @State initializer runs
    /// inside a SwiftUI view update, where they abort the app (AttributeGraph "setting value
    /// during update", crash of 2026-12-15). `scripts/check-debug-hooks.sh` enforces this.
    static func scheduleDebugLaunchHooks() {
        _ = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                   object: nil, queue: nil) { _ in
            MainActor.assumeIsolated {
                SidebarAccountBarSnapshots.runIfRequested() // inert without FONDATION_RENDER_ACCOUNT_BAR
                WordmarkHeroSnapshots.runIfRequested() // inert without FONDATION_RENDER_WORDMARK_HERO
                HealthSnapshots.runIfRequested() // inert without FONDATION_RENDER_HEALTH
                SettingsSnapshots.runIfRequested() // inert without FONDATION_RENDER_SETTINGS
                WhatsNewSnapshots.runIfRequested() // inert without FONDATION_RENDER_WHATS_NEW
                RemoteDesktopSetupSnapshots.runIfRequested() // inert without FONDATION_RENDER_RD_SETUP
                AppleMailSnapshots.runIfRequested() // inert without FONDATION_RENDER_APPLE_MAIL
            }
        }
    }
}
#endif
