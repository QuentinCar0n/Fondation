import FondationKit
import SwiftUI

// [bots] Live surfaces of a bot's page on the Mac (design review BOT-1): Today, Screen and Journal
// open in an inspector at the right of the conversation, in the right panel's place, so the user
// can watch the bot while talking to it. A segmented control in the page header picks the surface
// (Option-Command-1, 2, 3; the same key again closes it). Settings stay in their sheet (gear).

/// A live surface of a bot's page.
enum BotPane: String, CaseIterable, Identifiable {
    case today, screen, journal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: "Today"
        case .screen: "Screen"
        case .journal: "Journal"
        }
    }

    var shortcut: KeyEquivalent {
        switch self {
        case .today: "1"
        case .screen: "2"
        case .journal: "3"
        }
    }

    init?(tab: BotTab) {
        switch tab {
        case .today: self = .today
        case .screen: self = .screen
        case .journal: self = .journal
        case .conversation, .settings: return nil
        }
    }
}

/// The open surface (shared by the header control, the inspector and the window layout) and the
/// settings page a surface asked to open. The open surface is kept across launches.
@MainActor @Observable
final class BotPaneState {
    static let shared = BotPaneState()
    private static let key = "bots.inspectorPane"

    var pane: BotPane? = BotPane(rawValue: UserDefaults.standard.string(forKey: BotPaneState.key) ?? "") {
        didSet { UserDefaults.standard.set(pane?.rawValue, forKey: Self.key) }
    }
    /// Page the settings sheet opens on next (Today's "Settings…" opens "Checks in").
    var settingsStart: BotSheetDest?

    /// Opens the surface, or closes it when it is already open.
    func toggle(_ p: BotPane) {
        withAnimation(.snappy(duration: 0.2)) { pane = pane == p ? nil : p }
    }
}

/// Segmented control of the page header: Today (with the "Needs you" count), Screen, Journal.
struct BotPanePicker: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @State private var state = BotPaneState.shared
    @State private var proactive = BotProactiveStore.shared

    var body: some View {
        let n = proactive.needsYouCount(botId)
        // Solid tabs, the same control as the iPhone (Wave 2). The open tab clicked again closes
        // the inspector, as its shortcut does.
        BotSegmentedTabs(BotPane.allCases.map { BotSegment(id: $0, title: $0.title, badge: $0 == .today ? n : 0) },
                         selection: state.pane) { p in state.toggle(p) }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Bot surface")
        .help("Today, Screen and Journal (⌥⌘1, ⌥⌘2, ⌥⌘3)")
        .accessibilityIdentifier("fd.bot.header.panes")
        .background {
            // Option-Command-1, 2, 3 open a surface; the same key closes it.
            ForEach(BotPane.allCases) { p in
                Button("") { state.toggle(p) }
                    .keyboardShortcut(p.shortcut, modifiers: [.command, .option])
                    .opacity(0).frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// The inspector: the open surface under a slim title bar with a close button.
struct BotInspectorPanel: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    /// Opens the bot's settings sheet (on `BotPaneState.settingsStart` when set).
    let openSettings: () -> Void
    @State private var state = BotPaneState.shared
    @Environment(\.colorScheme) private var scheme

    static let width: CGFloat = 400

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(state.pane?.title ?? "")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(FStyle.fg(scheme))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    withAnimation(.snappy(duration: 0.2)) { state.pane = nil }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close")
                .accessibilityLabel("Close \(state.pane?.title ?? "panel")")
                .accessibilityIdentifier("fd.bot.inspector.close")
            }
            .padding(.leading, 20)
            .padding(.trailing, 12)
            .frame(height: 52)
            .overlay(alignment: .bottom) { Rectangle().fill(FStyle.fgMuted(scheme).opacity(0.12)).frame(height: 1) }

            Group {
                if let bot, let pane = state.pane {
                    switch pane {
                    case .today:
                        BotTodayTab(store: store, bot: bot, openConversation: {}, openSettings: {
                            state.settingsStart = .proactive
                            openSettings()
                        })
                    case .screen: BotScreenTab(store: store, bot: bot)
                    case .journal: BotJournalTab(store: store, bot: bot)
                    }
                } else {
                    Color.clear
                }
            }
            .environment(\.botInspectorCompact, true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .id(state.pane)
            .transition(.opacity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.bot.inspector")
    }
}

extension EnvironmentValues {
    /// [bots] The live surface is drawn in the narrow inspector (360 to 420 pt): Today's tiles go 2 x 2.
    @Entry var botInspectorCompact = false
}
