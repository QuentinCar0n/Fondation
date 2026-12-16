import ActivityKit
import AppIntents
import FondationWidgetCore
import SwiftUI
import WidgetKit

// Live Activity of a bot at work on the Mac (MobileBotActivity): status, last action (tool and
// short app name only) and a Stop button that stops every bot (BotStopAllIntent). Started and
// updated by the app, never by push.

struct FondationBotLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FondationBotAttributes.self) { context in
            BotLockScreenView(attributes: context.attributes, state: context.state)
                .activityBackgroundTint(Color(.systemBackground).opacity(0.6))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    BotStatusIcon(status: context.state.status).font(.system(size: 18, weight: .semibold))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(FondationBotText.headline(context.state.status))
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        BotTitleLines(attributes: context.attributes, state: context.state)
                        BotStopButton(status: context.state.status)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                BotStatusIcon(status: context.state.status)
            } compactTrailing: {
                Text(context.attributes.botName).lineLimit(1).frame(maxWidth: 64)
            } minimal: {
                BotStatusIcon(status: context.state.status)
            }
        }
    }
}

private struct BotStatusIcon: View {
    let status: String
    var body: some View {
        Image(systemName: FondationBotText.symbol(status)).foregroundStyle(tint)
    }

    private var tint: Color {
        switch status {
        case "working": .blue
        case "waiting_approval": .orange
        case "paused": .brown
        case "blocked", "stopped": .red
        default: .secondary
        }
    }
}

private struct BotTitleLines: View {
    let attributes: FondationBotAttributes
    let state: FondationBotAttributes.ContentState
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(attributes.botName).font(.system(size: 15, weight: .semibold)).lineLimit(1)
            Text(state.action.isEmpty ? FondationBotText.headline(state.status) : state.action)
                .font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

private struct BotStopButton: View {
    let status: String
    var body: some View {
        if FondationBotText.isLive(status) {
            Button(intent: BotStopAllIntent()) { Label("Stop all", systemImage: "stop.fill") }
                .tint(.red)
                .font(.system(size: 13, weight: .semibold))
                .buttonStyle(.bordered)
                .accessibilityLabel("Stop all bots")
        }
    }
}

private struct BotLockScreenView: View {
    let attributes: FondationBotAttributes
    let state: FondationBotAttributes.ContentState

    var body: some View {
        HStack(spacing: 12) {
            BotStatusIcon(status: state.status).font(.system(size: 22, weight: .semibold)).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(attributes.botName).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(FondationBotText.headline(state.status))
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                }
                if !state.action.isEmpty {
                    Text(state.action).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            BotStopButton(status: state.status)
        }
        .padding(16)
    }
}
