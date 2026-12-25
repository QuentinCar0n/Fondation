import ActivityKit
import AppIntents
import FondationWidgetCore
import SwiftUI
import WidgetKit

// Live Activity of a running turn. Started and
// updated by the app while it is connected to the machine (MSTurnActivity); with push to mobile,
// the machine also moves it while the app is closed. Stop while the turn works; Allow and Not now
// while it waits for an approval the app bound to this activity (TurnApprovalIntent).

struct FondationTurnLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FondationTurnAttributes.self) { context in
            TurnLockScreenView(attributes: context.attributes, state: context.state)
                .activityBackgroundTint(Color(.systemBackground).opacity(0.6))
                .widgetURL(URL(string: "fondation://thread/\(context.attributes.threadID)"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    TurnStatusIcon(phase: context.state.phase).font(.system(size: 26, weight: .semibold))
                        .frame(width: 32, height: 32)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    TurnTimer(state: context.state).font(.system(size: 14, weight: .medium)).monospacedDigit()
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        TurnTitleLines(attributes: context.attributes, state: context.state)
                        TurnActions(threadId: context.attributes.threadID, state: context.state)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                TurnStatusIcon(phase: context.state.phase).font(.system(size: 14, weight: .semibold))
            } compactTrailing: {
                if FStatus(turnPhase: context.state.phase).isNeedsYou {
                    HStack(spacing: 4) {
                        Circle().fill(FStatus.needsYouColor).frame(width: 6, height: 6)
                        Text(FStatus.needsYou.label).foregroundStyle(FStatus.needsYouColor)
                    }
                    .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                } else {
                    TurnTimer(state: context.state).monospacedDigit().frame(maxWidth: 44)
                }
            } minimal: {
                TurnStatusIcon(phase: context.state.phase)
            }
            .widgetURL(URL(string: "fondation://thread/\(context.attributes.threadID)"))
        }
    }
}

/// Status mark in the FStatus tone: amber only for "Needs you".
private struct TurnStatusIcon: View {
    let phase: String
    var body: some View {
        let status = FStatus(turnPhase: phase)
        Image(systemName: status.symbol).foregroundStyle(status.color)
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

/// Thread title, then what happens now: the step while it works, the approval target or the
/// status word while it waits.
private struct TurnTitleLines: View {
    let attributes: FondationTurnAttributes
    let state: FondationTurnAttributes.ContentState

    var body: some View {
        let status = FStatus(turnPhase: state.phase)
        VStack(alignment: .leading, spacing: 2) {
            Text(attributes.threadTitle).font(.system(size: 15, weight: .semibold)).lineLimit(1)
            if !state.asksWhole {
                Text(detail(status))
                    .font(.system(size: 13, weight: status.isNeedsYou ? .semibold : .regular))
                    .foregroundStyle(status.isNeedsYou ? AnyShapeStyle(FStatus.needsYouColor) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
        }
    }

    private func detail(_ status: FStatus) -> String {
        if status.isNeedsYou {
            if let t = state.target, !t.isEmpty { return "Needs your OK · \(t)" }
            return state.requestId == nil ? "Needs you on \(attributes.environment)" : "Needs your OK"
        }
        if status == .working, let step = state.step, !step.isEmpty { return step }
        return "\(FondationTurnText.headline(state.phase)) on \(attributes.environment)"
    }
}

private extension FondationTurnAttributes.ContentState {
    /// The whole request shows above Allow, on its own lines.
    var asksWhole: Bool { isWhole == true && requestId != nil && FStatus(turnPhase: phase).isNeedsYou }
}

/// Stop while the turn works; Allow and Not now for the approval this activity showed, Open and Not
/// now when the request is longer than what it shows. A question, or an approval the app could not
/// bind, opens the thread (widgetURL) instead.
private struct TurnActions: View {
    let threadId: String
    let state: FondationTurnAttributes.ContentState

    var body: some View {
        let status = FStatus(turnPhase: state.phase)
        if status.isNeedsYou, let rid = state.requestId {
            if state.asksWhole, let target = state.target {
                Text(target)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(FStatus.needsYouColor)
                    // The whole request always fits these three lines.
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .lineLimit(3).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Needs your OK: \(target)")
            }
            HStack(spacing: 8) {
                if state.asksWhole {
                    let primary = ApprovalVerb.primary(requestId: rid)
                    Button(intent: TurnApprovalIntent(threadId: threadId, requestId: rid, allow: true)) {
                        Text(primary.title()).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(FStatus.needsYouColor)
                    .foregroundStyle(FStatus.onNeedsYouColor)
                    .accessibilityHint(primary.hint(for: .command))
                } else if let url = URL(string: "fondation://thread/\(threadId)") {
                    Link(destination: url) {
                        Text("Open").frame(maxWidth: .infinity).padding(.vertical, 7)
                            .background(FStatus.needsYouColor, in: Capsule())
                    }
                    .foregroundStyle(FStatus.onNeedsYouColor)
                    .accessibilityHint("Opens the chat with the whole request")
                }
                Button(intent: TurnApprovalIntent(threadId: threadId, requestId: rid, allow: false)) {
                    Text(ApprovalVerb.notNow.title()).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .font(.system(size: 13, weight: .semibold))
        } else if status == .working {
            Button(intent: TurnStopIntent(threadId: threadId)) {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .font(.system(size: 13, weight: .semibold))
            .accessibilityLabel("Stop the turn")
        }
    }
}

private struct TurnLockScreenView: View {
    let attributes: FondationTurnAttributes
    let state: FondationTurnAttributes.ContentState

    var body: some View {
        let status = FStatus(turnPhase: state.phase)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                TurnStatusIcon(phase: state.phase)
                    .font(.system(size: 22, weight: .semibold))
                    .frame(width: 32)
                TurnTitleLines(attributes: attributes, state: state)
                Spacer(minLength: 8)
                TurnTimer(state: state).font(.system(size: 15, weight: .medium)).monospacedDigit()
            }
            TurnActions(threadId: attributes.threadID, state: state)
        }
        .padding(16)
        // A thin bar on top while the turn runs (static: Live Activities do not animate freely).
        .overlay(alignment: .top) {
            if status == .working {
                Capsule().fill(.tint.opacity(0.6)).frame(height: 2).padding(.horizontal, 16).padding(.top, 6)
            }
        }
    }
}
