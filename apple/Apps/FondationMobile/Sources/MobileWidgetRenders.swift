import FondationKit
import FondationWidgetCore
import SwiftUI
import UIKit

// Design check, not a user feature: with the launch argument `-FONDATION_WIDGETS_RENDER 1` the app draws
// every template in every family, in light, dark and tinted, into PNG files under
// Documents/widget-renders (one file per widget and size, and one contact sheet per appearance).

#if DEBUG
@MainActor
enum MobileWidgetRenders {
    static var requested: Bool { UserDefaults.standard.string(forKey: "FONDATION_WIDGETS_RENDER") != nil }

    static func run(templates: [CustomWidgetTemplate]) {
        guard !templates.isEmpty,
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let dir = docs.appendingPathComponent("widget-renders", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A fixed moment so clocks and "now" marks are stable between runs: 10:09 local time.
        let date = Calendar.current.date(bySettingHour: 10, minute: 9, second: 0, of: .now) ?? .now
        let looks: [(String, ColorScheme, Bool)] = [("light", .light, false), ("dark", .dark, false), ("tinted", .dark, true)]
        for (name, scheme, accented) in looks {
            for t in templates {
                for f in ["small", "medium", "large"] {
                    let card = CustomWidgetCard(widget: t.widget, family: f, date: date, interactive: false, accented: accented)
                        .padding(12)
                        .background(canvas(scheme))
                        .environment(\.colorScheme, scheme)
                    write(card, to: dir.appendingPathComponent("\(t.id)-\(f)-\(name).png"))
                }
            }
            let sheet = VStack(alignment: .leading, spacing: 24) {
                ForEach(templates) { t in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(t.name).textFont(15, weight: .semibold).foregroundStyle(scheme == .dark ? .white : .black)
                        HStack(alignment: .top, spacing: 20) {
                            ForEach(["small", "medium", "large"], id: \.self) { f in
                                CustomWidgetCard(widget: t.widget, family: f, date: date, interactive: false, accented: accented)
                            }
                        }
                    }
                }
            }
            .padding(32)
            .background(canvas(scheme))
            .environment(\.colorScheme, scheme)
            write(sheet, to: dir.appendingPathComponent("contact-sheet-\(name).png"))
        }
        print("widget-renders: \(dir.path)")
    }

    /// A Home Screen like backdrop, so glass and gradients read as they would there.
    private static func canvas(_ scheme: ColorScheme) -> some View {
        LinearGradient(colors: scheme == .dark ? [Color(white: 0.08), Color(white: 0.14)] : [Color(white: 0.93), Color(white: 0.86)],
                       startPoint: .top, endPoint: .bottom)
    }

    private static func write(_ view: some View, to url: URL) {
        let r = ImageRenderer(content: view)
        r.scale = 2
        if let data = r.uiImage?.pngData() { try? data.write(to: url) }
    }
}
#endif
