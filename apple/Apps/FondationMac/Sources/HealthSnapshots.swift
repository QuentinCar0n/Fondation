import AppKit
import FondationKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

#if DEBUG
/// FONDATION_RENDER_HEALTH=<folder>: renders the Health page with synthetic data (Home, metric
/// details, Accounts, opt-in, sidebar row) to PNG, dark and light, then quits. Design check only:
/// no daemon, no account, never real health data.
enum HealthSnapshots {
    @MainActor static func runIfRequested() {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_HEALTH"] else { return }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let model = HealthModel(demo: true)
        let off = HealthModel(demo: true)
        off.snapshot.enabled = false
        // Turned on, nothing synced yet: the two-step explainer on Home.
        let empty = HealthModel(demo: true)
        empty.snapshot.categories = empty.snapshot.categories.map { HealthCategoryState(id: $0.id, allowed: $0.allowed, days: []) }
        empty.snapshot.lastSyncMs = 0
        empty.snapshot.device = nil
        let cal = HealthMath.calendar()
        let scrub = cal.date(byAdding: .day, value: -9, to: cal.startOfDay(for: Date()))
        func page(_ m: HealthModel, _ still: HealthStill, height: CGFloat) -> some View {
            HealthPage(model: m, platform: .mac, chats: [
                HealthChatItem(id: "a", title: "Health · Sleep check-in", updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000) - 3_600_000),
                HealthChatItem(id: "b", title: "Health · Fitness plan", updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000) - 86_400_000 * 2),
            ], onAsk: { _, _ in }, still: still)
            .frame(width: 1040, height: height)
        }
        for scheme in [ColorScheme.dark, .light] {
            let tag = scheme == .dark ? "dark" : "light"
            write(page(model, HealthStill(), height: 1500), scheme, out.appendingPathComponent("mac-health-home-\(tag).png"))
            write(page(model, HealthStill(metric: .steps, range: .month, selection: scrub), height: 1000), scheme,
                  out.appendingPathComponent("mac-health-steps-1m-\(tag).png"))
            write(page(model, HealthStill(metric: .sleep, range: .month), height: 1180), scheme,
                  out.appendingPathComponent("mac-health-sleep-1m-\(tag).png"))
            write(page(model, HealthStill(metric: .restingHeartRate, range: .sixMonths), height: 1000), scheme,
                  out.appendingPathComponent("mac-health-resting-hr-6m-\(tag).png"))
            write(page(model, HealthStill(metric: .weight, range: .year), height: 1000), scheme,
                  out.appendingPathComponent("mac-health-weight-1y-\(tag).png"))
            write(page(model, HealthStill(tab: "Accounts"), height: 1250), scheme, out.appendingPathComponent("mac-health-accounts-\(tag).png"))
            write(page(off, HealthStill(), height: 1480), scheme, out.appendingPathComponent("mac-health-opt-in-\(tag).png"))
            write(page(empty, HealthStill(), height: 900), scheme, out.appendingPathComponent("mac-health-home-empty-\(tag).png"))
            let rows = VStack(alignment: .leading, spacing: 0) {
                SidebarHealthNavRow(active: false) {}
                SidebarHealthNavRow(active: true) {}
            }
            .padding(.vertical, 8)
            .frame(width: 280)
            .background(FStyle.canvas(scheme))
            write(rows, scheme, out.appendingPathComponent("mac-sidebar-health-row-\(tag).png"))
        }
        // iPhone layout of the same shared page (the phone app is dark only), 393 pt wide.
        func phone(_ m: HealthModel, _ still: HealthStill, height: CGFloat) -> some View {
            HealthPage(model: m, platform: .phone, onAsk: { _, _ in }, onClose: {}, still: still)
                .frame(width: 393, height: height)
        }
        write(phone(model, HealthStill(), height: 2350), .dark, out.appendingPathComponent("iphone-health-home-dark.png"))
        write(phone(model, HealthStill(metric: .restingHeartRate, range: .month, selection: scrub), height: 1250), .dark,
              out.appendingPathComponent("iphone-health-resting-hr-1m-dark.png"))
        write(phone(model, HealthStill(metric: .sleep, range: .week), height: 1400), .dark,
              out.appendingPathComponent("iphone-health-sleep-1w-dark.png"))
        write(phone(off, HealthStill(), height: 2000), .dark, out.appendingPathComponent("iphone-health-opt-in-dark.png"))
        write(phone(empty, HealthStill(), height: 1500), .dark, out.appendingPathComponent("iphone-health-home-empty-dark.png"))
        print("health snapshots written to \(out.path)")
        exit(0)
    }

    @MainActor private static func write<V: View>(_ view: V, _ scheme: ColorScheme, _ url: URL) {
        let r = ImageRenderer(content: view.environment(\.colorScheme, scheme))
        r.scale = 2
        guard let img = r.cgImage, let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }
}
#endif
