import ActivityKit
import FondationWidgetCore
import SwiftUI
import WidgetKit

// Live Activity of a running turn (T3 "Live Activities"). Started and updated by the app while it
// is connected to the machine (MSTurnActivity), never by push: no APNs key is needed.

struct FondationTurnLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FondationTurnAttributes.self) { context in
            TurnLockScreenView(attributes: context.attributes, state: context.state)
                .activityBackgroundTint(Color(.systemBackground).opacity(0.6))
                .widgetURL(URL(string: "fondation://thread/\(context.attributes.threadID)"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: FondationTurnText.symbol(context.state.phase))
                        .font(.system(size: 18, weight: .semibold))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    TurnTimer(state: context.state).font(.system(size: 14, weight: .medium)).monospacedDigit()
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.threadTitle).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        Text("\(FondationTurnText.headline(context.state.phase)) on \(context.attributes.environment)")
                            .font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image(systemName: FondationTurnText.symbol(context.state.phase))
            } compactTrailing: {
                TurnTimer(state: context.state).monospacedDigit().frame(maxWidth: 44)
            } minimal: {
                Image(systemName: FondationTurnText.symbol(context.state.phase))
            }
            .widgetURL(URL(string: "fondation://thread/\(context.attributes.threadID)"))
        }
    }
}

private struct TurnTimer: View {
    let state: FondationTurnAttributes.ContentState
    var body: some View {
        if FondationTurnText.isFinal(state.phase) {
            Text(FondationTurnText.headline(state.phase))
        } else {
            Text(timerInterval: state.startedAt...Date.distantFuture, countsDown: false)
        }
    }
}

private struct TurnLockScreenView: View {
    let attributes: FondationTurnAttributes
    let state: FondationTurnAttributes.ContentState

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: FondationTurnText.symbol(state.phase))
                .font(.system(size: 22, weight: .semibold))
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(attributes.threadTitle).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Text("\(FondationTurnText.headline(state.phase)) on \(attributes.environment)")
                    .font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            TurnTimer(state: state).font(.system(size: 15, weight: .medium)).monospacedDigit()
        }
        .padding(16)
    }
}
