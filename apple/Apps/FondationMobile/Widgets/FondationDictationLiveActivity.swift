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
            DictationLockScreenView(attributes: context.attributes, state: context.state.shown(stale: context.isStale))
                .activityBackgroundTint(Color(.systemBackground).opacity(0.6))
                .widgetURL(URL(string: "fondation://dictation"))
        } dynamicIsland: { context in
            let state = context.state.shown(stale: context.isStale) // a killed app no longer records (#19)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        FondationMark(height: 22)
                        DictationDot(status: state.status)
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    DictationClock(state: state).font(.system(size: 15, weight: .medium)).monospacedDigit()
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(FondationDictationText.headline(state.status, segments: state.segments))
                                .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                            Spacer()
                            if !FondationDictationText.isFinal(state.status) {
                                DictationMeter(level: state.level, active: state.status == "recording")
                            }
                        }
                        if let m = state.message, !m.isEmpty {
                            Text(m).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(FondationDictationText.isFinal(state.status) ? 2 : 1)
                        }
                        DictationButtons(status: state.status)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                HStack(spacing: 5) {
                    FondationMark(height: 18)
                    DictationDot(status: state.status).accessibilityLabel(FondationDictationText.headline(state.status))
                }
            } compactTrailing: {
                // The island of the folding iPhone leaves about 30 pt here: the time gets smaller, it is never cut.
                DictationClock(state: state).font(FondationDictationText.isOpen(state.status) ? .footnote : .body).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.5).frame(maxWidth: 44)
            } minimal: {
                DictationDot(status: state.status).accessibilityLabel(FondationDictationText.headline(state.status))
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
        case "starting": Image(systemName: "mic.fill").foregroundStyle(.secondary)
        case "transcribing": Image(systemName: "waveform").foregroundStyle(.secondary)
        case "stopped": Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        default: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }
}

private struct DictationClock: View {
    let state: FondationDictationAttributes.ContentState
    var body: some View {
        switch state.status {
        case "starting": Text(FondationDictationText.clock(0))
        // Paused: the clock stops at the pause (#19). As plain text: iOS cuts its own paused clock in a narrow island.
        case "paused": Text(FondationDictationText.clock((state.pausedAt ?? .now).timeIntervalSince(state.startedAt)))
        case "recording", "warning": Text(timerInterval: state.startedAt...Date.distantFuture, countsDown: false)
        default: Image(systemName: "text.bubble")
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
        if FondationDictationText.isOpen(status) {
            HStack(spacing: 8) {
                if status == "paused" {
                    Button(intent: DictationResumeIntent()) { Label("Resume", systemImage: "play.fill") }
                } else if status != "starting" {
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
        let final = FondationDictationText.isFinal(state.status)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    FondationMark(height: 30)
                    DictationDot(status: state.status).font(.system(size: 22, weight: .semibold))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(FondationDictationText.headline(state.status, segments: state.segments))
                        .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    // The reason of an end is read whole.
                    Text(state.message ?? attributes.label).font(.footnote).foregroundStyle(.secondary).lineLimit(final ? 2 : 1)
                }
                Spacer(minLength: 8)
                if !final { DictationMeter(level: state.level, active: state.status == "recording") }
                DictationClock(state: state).font(.system(size: 15, weight: .medium)).monospacedDigit()
            }
            DictationButtons(status: state.status)
        }
        .padding(16)
    }
}
