import FondationWidgetCore
import SwiftUI
import WidgetKit

// "Custom widget": any widget the user made in Fondation (spec v1), picked in the widget's configuration.
// At each timeline reload the extension asks the daemon for fresh data (8 s at most, same network or
// Fondation Connect address the app saved), falls back to the App Group cache, and plans entries: one per
// minute for an hour when the widget shows a clock, else one, then a reload after `refreshMinutes`.

struct CustomWidgetEntry: TimelineEntry {
    let date: Date
    let widget: CustomWidget?
    let configured: Bool
}

struct CustomWidgetProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> CustomWidgetEntry {
        .init(date: .now, widget: CustomWidgetStore.read().first, configured: true)
    }

    func snapshot(for configuration: CustomWidgetConfigIntent, in context: Context) async -> CustomWidgetEntry {
        .init(date: .now, widget: pick(configuration, from: CustomWidgetStore.read()), configured: configuration.widget != nil)
    }

    func timeline(for configuration: CustomWidgetConfigIntent, in context: Context) async -> Timeline<CustomWidgetEntry> {
        var widgets = CustomWidgetStore.read()
        if let base = CustomWidgetStore.daemonURL,
           let fresh = try? await CustomWidgetClient(baseURL: base).list(timeout: 8) {
            widgets = fresh.widgets
            CustomWidgetStore.write(widgets)
        }
        let widget = pick(configuration, from: widgets)
        let now = Date()
        let minutes = max(widget?.refreshMinutes ?? 30, 5)
        var dates = [now]
        if let w = widget, Self.showsClock(w) {
            let start = Calendar.current.dateInterval(of: .minute, for: now)?.end ?? now
            dates += (0..<60).map { start.addingTimeInterval(Double($0) * 60) }
        } else if let w = widget, Self.countsDays(w) {
            dates.append(Calendar.current.startOfDay(for: now).addingTimeInterval(86_400))
        }
        let entries = dates.map { CustomWidgetEntry(date: $0, widget: widget, configured: configuration.widget != nil) }
        return Timeline(entries: entries, policy: .after(now.addingTimeInterval(Double(minutes) * 60)))
    }

    private func pick(_ c: CustomWidgetConfigIntent, from widgets: [CustomWidget]) -> CustomWidget? {
        if let id = c.widget?.id { return widgets.first { $0.id == id } }
        return widgets.first
    }

    /// A `date` node that draws the current time.
    static func showsClock(_ w: CustomWidget) -> Bool {
        guard let data = try? JSONEncoder().encode(w.layouts), let s = String(data: data, encoding: .utf8) else { return false }
        return s.contains("\"now\"")
    }

    static func countsDays(_ w: CustomWidget) -> Bool {
        guard let data = try? JSONEncoder().encode(w.layouts), let s = String(data: data, encoding: .utf8) else { return false }
        return s.contains("| days")
    }
}

struct FondationCustomWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: CustomWidgetStore.kind, intent: CustomWidgetConfigIntent.self, provider: CustomWidgetProvider()) { entry in
            CustomWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Custom widget")
        .description("A widget you made in Fondation. Ask an agent for one, or start from a template.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct CustomWidgetEntryView: View {
    let entry: CustomWidgetEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode

    private var familyName: String {
        switch family {
        case .systemSmall: "small"
        case .systemLarge, .systemExtraLarge: "large"
        default: "medium"
        }
    }

    var body: some View {
        if let w = entry.widget {
            CustomWidgetBody(widget: w, family: familyName, date: entry.date, accented: renderingMode != .fullColor)
                .containerBackground(for: .widget) { CustomWidgetGround(widget: w) }
                .widgetURL(URL(string: "fondation://widgets/\(w.id)"))
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: "square.grid.2x2.fill").font(.system(size: 22)).foregroundStyle(.tint)
                Spacer(minLength: 0)
                Text("Make your own widgets").font(.system(size: 15, weight: .semibold))
                Text("Open Fondation to pick a template.").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .containerBackground(.fill.tertiary, for: .widget)
            .widgetURL(URL(string: "fondation://widgets"))
        }
    }
}
