import FondationWidgetCore
import SwiftUI
import WidgetKit

// [ios-parity2] Extension WidgetKit (T3 apps/mobile/src/widgets) : « Agents » (AgentActivityWidget.tsx) et
// « Usage » (SubscriptionUsage.tsx). L'app publie un instantané dans le groupe d'apps (MobileWidgetPublisher) ;
// le widget ne fait aucun appel réseau. Toucher le widget ouvre l'app (fondation://thread/<id> ou fondation://usage).

@main
struct FondationWidgetsBundle: WidgetBundle {
    var body: some Widget {
        FondationAgentActivityWidget()
        FondationSubscriptionUsageWidget()
        // Widgets the user made ("Make your own widgets", FondationCustomWidget.swift).
        FondationCustomWidget()
        FondationTurnLiveActivity()
        FondationDictationLiveActivity()
        FondationBotLiveActivity()
    }
}

struct FondationWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: FondationWidgetSnapshot?
}

/// Une entrée maintenant, puis une à chaque échéance (agents périmés, limites expirées), comme
/// T3 subscriptionUsageTimeline et agentActivityWidgetTimeline.
struct FondationWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> FondationWidgetEntry { .init(date: .now, snapshot: nil) }

    func getSnapshot(in context: Context, completion: @escaping (FondationWidgetEntry) -> Void) {
        completion(.init(date: .now, snapshot: FondationWidgetStore.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<FondationWidgetEntry>) -> Void) {
        let now = Date()
        let snap = FondationWidgetStore.read()
        var dates = [now]
        if let exp = snap?.usage?.expiresAt, exp > now { dates.append(exp) }
        if let a = snap?.agents {
            let stale = a.updatedAt.addingTimeInterval(FondationWidgetText.agentsStaleAfter)
            if stale > now { dates.append(stale) }
        }
        completion(Timeline(entries: dates.sorted().map { .init(date: $0, snapshot: snap) }, policy: .never))
    }
}

// MARK: - Agents

struct FondationAgentActivityWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: FondationWidgetStore.agentsKind, provider: FondationWidgetProvider()) { entry in
            AgentActivityView(entry: entry)
        }
        .configurationDisplayName("Agents")
        .description("Agents working, waiting for you, or done.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

struct AgentActivityView: View {
    let entry: FondationWidgetEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode

    private var small: Bool { family == .systemSmall || family == .accessoryRectangular }

    var body: some View {
        let agents = entry.snapshot?.agents
        let rows = agents?.rows(at: entry.date) ?? []
        let shown = Array(rows.prefix(small ? 2 : 4))
        VStack(alignment: .leading, spacing: small ? 4 : 6) {
            HStack(spacing: 6) {
                Text(agents?.environment.isEmpty == false ? agents!.environment : FondationWidgetText.app)
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                if let a = agents {
                    let summary = a.summary(at: entry.date, small: small)
                    if !summary.isEmpty {
                        Text(summary).font(.system(size: 11, weight: .medium))
                            .foregroundStyle(rows.first.map { tint($0.phase) } ?? .secondary).lineLimit(1)
                    }
                }
            }
            if shown.isEmpty {
                Spacer(minLength: 0)
                Text(agents?.emptyMessage ?? FondationWidgetText.openToLoad)
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 0)
            } else {
                ForEach(shown) { row in
                    HStack(spacing: 6) {
                        Text(row.title).font(.system(size: small ? 12 : 13, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(FondationWidgetSnapshot.Agents.status(row.phase))
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(tint(row.phase)).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
        .widgetURL(rows.first.flatMap { URL(string: "fondation://thread/\($0.threadId)") })
    }

    /// Teintes T3 phaseTint ; monochromes en mode accentué ou verrouillé.
    private func tint(_ phase: String) -> Color {
        if renderingMode != .fullColor { return .primary }
        switch phase {
        case "waiting_for_approval": return .orange
        case "waiting_for_input": return .indigo
        case "failed": return .red
        case "completed": return .green
        case "stale": return .secondary
        default: return .blue
        }
    }
}

// MARK: - Usage

struct FondationSubscriptionUsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: FondationWidgetStore.usageKind, provider: FondationWidgetProvider()) { entry in
            SubscriptionUsageView(entry: entry)
        }
        .configurationDisplayName("Usage limits")
        .description("Subscription limits left for Claude and Codex.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct SubscriptionUsageView: View {
    let entry: FondationWidgetEntry
    @Environment(\.widgetFamily) private var family

    private var maxWindows: Int { family == .systemSmall ? 1 : 2 }

    var body: some View {
        let usage = entry.snapshot?.usage
        let providers = usage?.present(at: entry.date, maxWindows: maxWindows) ?? []
        VStack(alignment: .leading, spacing: 6) {
            if providers.isEmpty {
                Spacer(minLength: 0)
                Text(usage == nil ? FondationWidgetText.tapToConnect : FondationWidgetText.noLimits)
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else if family == .systemMedium {
                // Medium is wide, not tall: providers side by side, so two providers with two windows
                // each (the common case) fit the ~140 pt content height instead of being clipped.
                HStack(alignment: .top, spacing: 14) {
                    ForEach(providers, id: \.driver) { p in
                        providerBlock(p, checkedAt: usage?.checkedAt).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Spacer(minLength: 0)
            } else {
                ForEach(providers, id: \.driver) { p in providerBlock(p, checkedAt: usage?.checkedAt) }
                Spacer(minLength: 0)
            }
            footer(usage, hidden: family == .systemSmall ? 0 : usage?.hiddenCount(at: entry.date, maxWindows: maxWindows) ?? 0)
        }
        .containerBackground(.fill.tertiary, for: .widget)
        .widgetURL(URL(string: "fondation://usage"))
    }

    @ViewBuilder
    private func providerBlock(_ p: FondationWidgetProviderView, checkedAt: Date?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(p.name).font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 2)
                if p.windows.isEmpty {
                    Text(p.hasLimits ? FondationWidgetText.openApp : FondationWidgetText.notApplicable)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(p.accessibility)
            ForEach(p.windows) { w in
                let reset = FondationWidgetProviderView.resetLabel(w, checkedAt: checkedAt) { $0.formatted(date: .omitted, time: .shortened) }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("\(w.remaining)%").font(.system(size: family == .systemSmall ? 20 : 15, weight: .semibold)).monospacedDigit()
                        Text(FondationWidgetText.left).font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer(minLength: 2)
                        Text(w.label).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    Gauge(value: Double(w.remaining), in: 0...100) { EmptyView() }
                        .gaugeStyle(.linearCapacity).tint(p.driver == "codex" ? .primary : .orange)
                    if family != .systemSmall {
                        Text(reset).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(FondationWidgetText.windowAccessibility(provider: p.name, window: w.label, remaining: w.remaining,
                                                                            reset: reset, detail: p.detail))
                .accessibilityValue(FondationWidgetText.windowPercentLeft(w.label, w.remaining))
            }
        }
    }

    /// "As of" and "N more in Fondation" share one line.
    @ViewBuilder
    private func footer(_ usage: FondationWidgetSnapshot.Usage?, hidden: Int) -> some View {
        if usage?.checkedAt != nil || hidden > 0 {
            HStack(spacing: 6) {
                if let at = usage?.checkedAt {
                    Text(FondationWidgetText.asOf(at.formatted(date: .omitted, time: .shortened))).foregroundStyle(.tertiary)
                }
                if hidden > 0 { Text(FondationWidgetText.moreInApp(hidden)).foregroundStyle(.secondary) }
            }
            .font(.system(size: 10))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
    }
}
