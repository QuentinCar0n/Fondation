import FondationKit
import SwiftUI

struct GroupDialogState {
    let ids: [String]
    let renaming: String?
}

enum MainPage: String {
    case pullRequests, issues, usage, workflows, health
    case bot
    case automation

    /// Registry descriptor (Kit `Extensions/CoreMainPages.swift`, plan task 3.6): id = raw value.
    var descriptor: MainPageDescriptor {
        switch self {
        case .pullRequests: .macPullRequests
        case .issues: .macIssues
        case .usage: .macUsage
        case .workflows: .macWorkflows
        case .bot: .macBot
        case .automation: .macAutomation
        case .health: .macHealth
        }
    }

    var title: String { descriptor.title }

    /// Shown now: a core page, or a page whose extension is enabled.
    @MainActor var isAvailable: Bool {
        ContributionRegistry.shared.showsMainPage(rawValue, .macos, catalog: .shared)
    }
}

/// The Automations main page, or a note while the extension is off (plan task 3.6).
struct AutomationMainPage: View {
    let automationId: String
    @Binding var tab: AutomationTab
    let onClose: () -> Void

    var body: some View {
        if MainPage.automation.isAvailable {
            AutomationPage(automationId: automationId, tab: $tab, onClose: onClose)
        } else {
            ContentUnavailableView("Automations is off", systemImage: "clock",
                                   description: Text("Turn it on in Settings > Extensions."))
        }
    }
}

extension Notification.Name {
    static let fondationCommand = Notification.Name("fondation.command")
    /// Opens or closes the composer's model and effort picker (catalog `composer.effort`, `modelPicker.toggle`).
    static let fondationModelPickerToggle = Notification.Name("fondation.modelPicker.toggle")
}

struct PaletteRowStyle: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(hover || configuration.isPressed ? 0.07 : 0)))
            .onHover { hover = $0 }
    }
}

/// Snooze et non-lu : état local par appareil.
@MainActor
@Observable
final class ThreadSnoozeStore {
    private(set) var until: [String: Double]
    private(set) var unread: Set<String>
    private let d = UserDefaults.standard

    init() {
        until = (d.dictionary(forKey: "fondation.snoozes") as? [String: Double]) ?? [:]
        unread = Set(d.stringArray(forKey: "fondation.unread") ?? [])
    }

    static let presets: [(String, () -> Date)] = [
        ("In 1 hour", { Date().addingTimeInterval(3600) }),
        ("In 3 hours", { Date().addingTimeInterval(3 * 3600) }),
        ("Today 18:00", { Calendar.current.date(bySettingHour: 18, minute: 0, second: 0, of: Date()) ?? Date() }),
        ("Tomorrow 09:00", { Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date().addingTimeInterval(86400)) ?? Date() }),
        ("Next week", { Date().addingTimeInterval(7 * 86400) }),
    ]

    var snoozedIds: [String] { until.filter { $0.value > Date().timeIntervalSince1970 }.map(\.key) }
    func isSnoozed(_ id: String) -> Bool { (until[id] ?? 0) > Date().timeIntervalSince1970 }
    func snooze(_ id: String, until date: Date) { until[id] = date.timeIntervalSince1970; save() }
    func wake(_ id: String) { until[id] = nil; save() }
    func isUnread(_ id: String) -> Bool { unread.contains(id) }
    func markUnread(_ id: String) { unread.insert(id); save() }
    func markRead(_ id: String) { if unread.remove(id) != nil { save() } }
    private func save() {
        d.set(until, forKey: "fondation.snoozes")
        d.set(Array(unread), forKey: "fondation.unread")
    }
}

extension TurnItem {
    /// Texte cherchable par la barre "Find in thread" (⌘F).
    var searchableText: String {
        ([kind.text, kind.command, kind.path, kind.title, kind.markdown, kind.message, kind.summary, kind.body, kind.query, kind.caption]
            + (kind.media ?? []).flatMap { [$0.caption, $0.alt, $0.filename] })
            .compactMap { $0 }.joined(separator: " ")
    }
}
