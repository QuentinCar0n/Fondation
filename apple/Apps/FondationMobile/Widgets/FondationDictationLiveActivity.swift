import ActivityKit
import AppIntents
import FondationWidgetCore
import SwiftUI
import WidgetKit

// Live Activity d'une dictée (MSDictationActivity) : marque Fondation, point rouge, durée, niveau du micro, Stop et
// Pause. Après l'arrêt : « Transcribing… n segments ». Toucher ramène à l'app (fondation://dictation).

struct FondationDictationLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FondationDictationAttributes.self) { context in
            DictationLockScreenView(attributes: context.attributes, state: context.state)
                .activityBackgroundTint(Color(.systemBackground).opacity(0.6))
                .widgetURL(URL(string: "fondation://dictation"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        FondationMark(height: 22)
                        DictationDot(status: context.state.status)
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    DictationClock(state: context.state).font(.system(size: 15, weight: .medium)).monospacedDigit()
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(FondationDictationText.headline(context.state.status, segments: context.state.segments))
                                .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                            Spacer()
                            DictationMeter(level: context.state.level, active: context.state.status == "recording")
                        }
                        if let m = context.state.message, !m.isEmpty {
                            Text(m).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        DictationButtons(status: context.state.status)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                HStack(spacing: 5) {
                    FondationMark(height: 18)
                    DictationDot(status: context.state.status)
                }
            } compactTrailing: {
                DictationClock(state: context.state).monospacedDigit().frame(maxWidth: 44)
            } minimal: {
                DictationDot(status: context.state.status)
            }
            .widgetURL(URL(string: "fondation://dictation"))
        }
    }
}

private struct DictationDot: View {
    let status: String
    var body: some View {
        switch status {
        case "recording": Image(systemName: "record.circle.fill").foregroundStyle(.red)
        case "paused": Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
        case "warning": Image(systemName: "mic.slash.fill").foregroundStyle(.yellow)
        case "transcribing": Image(systemName: "waveform").foregroundStyle(.secondary)
        default: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }
}

private struct DictationClock: View {
    let state: FondationDictationAttributes.ContentState
    var body: some View {
        if state.status == "recording" || state.status == "warning" || state.status == "paused" {
            // Paused: the clock stops at the pause (#19).
            Text(timerInterval: state.startedAt...Date.distantFuture, pauseTime: state.status == "paused" ? state.pausedAt : nil, countsDown: false)
        } else {
            Image(systemName: "text.bubble")
        }
    }
}

/// Niveau du micro : cinq barres.
private struct DictationMeter: View {
    let level: Double
    let active: Bool
    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<5, id: \.self) { i in
                let on = active && level * 5 > Double(i) * 0.6
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(on ? Color.red : Color.secondary.opacity(0.35))
                    .frame(width: 3, height: CGFloat(6 + i * 3))
            }
        }
        .accessibilityLabel(active ? "Microphone level" : "Microphone idle")
    }
}

private struct DictationButtons: View {
    let status: String
    var body: some View {
        if status == "recording" || status == "paused" || status == "warning" {
            HStack(spacing: 8) {
                if status == "paused" {
                    Button(intent: DictationResumeIntent()) { Label("Resume", systemImage: "play.fill") }
                } else {
                    Button(intent: DictationPauseIntent()) { Label("Pause", systemImage: "pause.fill") }
                }
                Button(intent: DictationStopIntent()) { Label("Stop", systemImage: "stop.fill") }
                    .tint(.red)
            }
            .font(.system(size: 13, weight: .semibold))
            .buttonStyle(.bordered)
        }
    }
}

private struct DictationLockScreenView: View {
    let attributes: FondationDictationAttributes
    let state: FondationDictationAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    FondationMark(height: 30)
                    DictationDot(status: state.status).font(.system(size: 22, weight: .semibold))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(FondationDictationText.headline(state.status, segments: state.segments))
                        .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(state.message ?? attributes.label).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                DictationMeter(level: state.level, active: state.status == "recording")
                DictationClock(state: state).font(.system(size: 15, weight: .medium)).monospacedDigit()
            }
            DictationButtons(status: state.status)
        }
        .padding(16)
    }
}
