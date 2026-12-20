import AppKit
import FondationKit
import SwiftUI

/// Debug proof renders of the Automations UI (docs/automations/proofs/).
///
/// `FONDATION_AUTOMATIONS_SNAPSHOT=<dir>` renders the sidebar section and every tab of the
/// Automation page from `AutomationsSample.store()` in light and dark, writes PNGs to `<dir>`
/// and exits. It runs before the app starts the daemon, so it never talks to one.
/// Compiled out of Release builds.
#if DEBUG
@MainActor
enum AutomationsSnapshot {
    static func runIfRequested() {
        #if DEBUG
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_AUTOMATIONS_SNAPSHOT"], !dir.isEmpty else { return }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let sample = AutomationsSample.store()
        let vm = FondationStoreViewModel()
        guard let id = sample.automations.first?.id else { exit(1) }
        var written: [String] = []
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            for tab in AutomationTab.allCases {
                let view = SnapshotWindow(store: vm, automations: sample, id: id, tab: tab)
                let name = "mac-automation-\(tab.rawValue)-\(suffix).png"
                if render(view, scheme: scheme, size: CGSize(width: 1180, height: tab == .settings ? 900 : 780), to: out.appendingPathComponent(name)) {
                    written.append(name)
                }
            }
            let gallery = AutomationTemplateGallery(automations: sample) { _ in }
            let gname = "mac-automation-gallery-\(suffix).png"
            if render(gallery, scheme: scheme, size: CGSize(width: 720, height: 560), to: out.appendingPathComponent(gname)) {
                written.append(gname)
            }
        }
        print("automations snapshot: wrote \(written.count) files to \(out.path)")
        exit(written.isEmpty ? 1 : 0)
        #endif
    }

    /// Lays the view out in an offscreen window (AppKit controls render for real), then caches it.
    private static func render<V: View>(_ view: V, scheme: ColorScheme, size: CGSize, to url: URL) -> Bool {
        let root = view.environment(\.colorScheme, scheme).frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
        window.orderFrontRegardless()
        // Let SwiftUI settle (layout passes, images, onAppear state).
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        window.orderOut(nil)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }
}

/// Sidebar + page, as in the app window.
private struct SnapshotWindow: View {
    let store: FondationStoreViewModel
    let automations: AutomationsStore
    let id: String
    @State var tab: AutomationTab
    @Environment(\.colorScheme) private var scheme

    init(store: FondationStoreViewModel, automations: AutomationsStore, id: String, tab: AutomationTab) {
        self.store = store
        self.automations = automations
        self.id = id
        _tab = State(initialValue: tab)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 40)
                AutomationsSidebarSection(store: store, automations: automations, activeId: id, onOpen: { _ in }, live: false)
                Text("Bots").font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
                    .padding(.leading, 18).frame(height: 26)
                Spacer()
            }
            .frame(width: 260)
            .background(FStyle.sidebarOpaque(scheme))
            Rectangle().fill(FStyle.panelDivider(scheme)).frame(width: 1)
            AutomationPage(automations: automations, automationId: id, tab: $tab)
        }
    }
}
#endif
