import AppIntents
import FondationWidgetCore
import Foundation
import WidgetKit

// App Intents of custom widgets: the button tap (runs in the widget extension, or in the app for its
// previews) and the configuration that picks which saved widget a Home Screen widget shows.

/// Notifications of custom widgets (plain constants, kept off `Notification.Name` so they do not widen
/// the implicit member lookups of the app's long `.onReceive` chains).
enum CustomWidgetNotifications {
    /// Posted in the app's process after a widget action changed a widget (previews redraw).
    static let changed = Notification.Name("fondation.customWidgets.changed")
    /// `fondation://widgets[/onboarding|/gallery|/<id>]`.
    static let open = Notification.Name("fondation.widgets.open")
    static let dismiss = Notification.Name("fondation.widgets.dismiss")
}

/// A button of a custom widget: the state change shows at once, then the daemon applies it (and reads
/// sources again for `refresh` and `command`).
struct CustomWidgetActionIntent: AppIntent {
    static let title: LocalizedStringResource = "Run widget action"
    static let isDiscoverable = false

    @Parameter(title: "Widget") var widgetId: String
    @Parameter(title: "Action") var action: String

    init() {}

    init(widgetId: String, action: String) {
        self.widgetId = widgetId
        self.action = action
    }

    func perform() async throws -> some IntentResult {
        var widgets = CustomWidgetStore.read()
        if let i = widgets.firstIndex(where: { $0.id == widgetId }) {
            if widgets[i].applyLocally(action: action) {
                CustomWidgetStore.write(widgets)
                WidgetCenter.shared.reloadTimelines(ofKind: CustomWidgetStore.kind)
            }
        }
        if let base = CustomWidgetStore.daemonURL,
           let updated = try? await CustomWidgetClient(baseURL: base).run(action: action, widget: widgetId) {
            CustomWidgetStore.update(updated)
            await MainActor.run {
                NotificationCenter.default.post(name: CustomWidgetNotifications.changed, object: updated)
            }
        }
        WidgetCenter.shared.reloadTimelines(ofKind: CustomWidgetStore.kind)
        return .result()
    }
}

/// A saved widget, as the widget configuration lists it.
struct CustomWidgetEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Widget"
    static let defaultQuery = CustomWidgetQuery()

    var id: String
    var name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct CustomWidgetQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [CustomWidgetEntity] {
        CustomWidgetStore.read().filter { identifiers.contains($0.id) }.map { .init(id: $0.id, name: $0.name) }
    }

    func suggestedEntities() async throws -> [CustomWidgetEntity] {
        CustomWidgetStore.read().map { .init(id: $0.id, name: $0.name) }
    }

    func defaultResult() async -> CustomWidgetEntity? {
        CustomWidgetStore.read().first.map { .init(id: $0.id, name: $0.name) }
    }
}

struct CustomWidgetConfigIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Custom widget"
    static let description = IntentDescription("Shows one of the widgets you made in Fondation.")

    @Parameter(title: "Widget") var widget: CustomWidgetEntity?

    init() {}
}
