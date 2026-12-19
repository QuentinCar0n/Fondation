#if os(macOS)
import AppKit
import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import FondationKit

/// Design check only: `FD_HEALTH_RENDER=<folder> swift test --filter HealthRenderTests` writes the
/// Health screens with sample data (phone and Mac widths, light, dark, an accessibility text size)
/// to PNG. Skipped without the variable. Never real health data.
@Suite("Health render")
@MainActor
struct HealthRenderTests {
    @Test func renderScreens() throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_HEALTH_RENDER"] else { return }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let model = HealthModel(demo: true)
        let off = HealthModel(demo: true)
        off.snapshot.enabled = false
        let empty = HealthModel(demo: true)
        empty.snapshot.categories = empty.snapshot.categories.map { HealthCategoryState(id: $0.id, allowed: $0.allowed, days: []) }
        empty.snapshot.lastSyncMs = 0
        let cal = HealthMath.calendar()
        let scrub = cal.date(byAdding: .day, value: -9, to: cal.startOfDay(for: Date()))

        func page(_ m: HealthModel, _ p: HealthPlatform, _ still: HealthStill) -> some View {
            HealthPage(model: m, platform: p, chats: [
                HealthChatItem(id: "a", title: "Health · Sleep check-in", updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000) - 3_600_000),
            ], onAsk: { _, _ in }, onClose: p == .phone ? {} : nil, still: still)
        }
        let screens: [(String, HealthModel, HealthStill)] = [
            ("home", model, HealthStill()),
            ("steps-m", model, HealthStill(metric: .steps, range: .month, selection: scrub)),
            ("steps-d", model, HealthStill(metric: .steps, day: true)),
            ("sleep-w", model, HealthStill(metric: .sleep, range: .week)),
            ("rhr-6m", model, HealthStill(metric: .restingHeartRate, range: .sixMonths)),
            ("weight-y", model, HealthStill(metric: .weight, range: .year)),
            ("accounts", model, HealthStill(tab: "Accounts")),
            ("records", model, HealthStill(tab: "Records")),
            ("setup", off, HealthStill()),
            ("empty", empty, HealthStill()),
        ]
        let only = ProcessInfo.processInfo.environment["FD_HEALTH_RENDER_ONLY"].flatMap { $0.isEmpty ? nil : $0 }.map { Set($0.split(separator: ",").map(String.init)) }
        for (name, m, still) in screens where only?.contains(name) ?? true {
            for scheme in [ColorScheme.light, .dark] {
                let tag = scheme == .dark ? "dark" : "light"
                let tall = name == "home" || name == "setup"
                write(page(m, .phone, still).frame(width: 393, height: tall ? 5000 : 2600), scheme, .large,
                      out.appendingPathComponent("phone-\(name)-\(tag).png"))
                write(page(m, .mac, still).frame(width: 1040, height: tall ? 2700 : 1700), scheme, .large,
                      out.appendingPathComponent("mac-\(name)-\(tag).png"))
            }
            if ["home", "steps-m", "setup"].contains(name) {
                write(page(m, .phone, still).frame(width: 393, height: name == "home" ? 8000 : 5000), .light, .accessibility3,
                      out.appendingPathComponent("phone-\(name)-ax3-light.png"), scale: 1)
            }
        }
    }

    private func write<V: View>(_ view: V, _ scheme: ColorScheme, _ size: DynamicTypeSize, _ url: URL, scale: CGFloat = 2) {
        let r = ImageRenderer(content: view.environment(\.colorScheme, scheme).environment(\.dynamicTypeSize, size))
        r.scale = scale
        guard let img = r.cgImage, let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }
}
#endif
