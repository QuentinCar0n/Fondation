import FondationKit
import SwiftUI

/// "Worked for 2m" / "Working for 2m" fold of a turn, with its steps inside (iOS copy in MobileChrome.swift).
struct WorkedForRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineContext) private var context
    @Environment(\.timelineStore) private var store
    @UIModeSetting private var mode
    let items: [TurnItem]
    let durationMs: Int64
    let running: Bool
    let render: (TurnItem) -> AnyView
    /// Open or closed, kept outside the row so a rebuild while the turn streams keeps it (issue #7).
    @State private var folds = WorkFoldExpansion.shared
    private var expanded: Bool {
        folds.isExpanded(items, running: running)
    }
    private func toggle() {
        let waiting = store?.currentPage?.thread.runState.waitingRunId
        folds.set(!expanded, items, waiting: waiting != nil && waiting == items.first?.runId && FActivity.usesActivityRow(mode))
    }

    /// Simple mode: the working row under the thread opened these steps and closes them (issue #7),
    /// so they have no header of their own.
    private var stepsOnly: Bool { running && FActivity.usesActivityRow(mode) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !stepsOnly {
                Button {
                    withAnimation(.snappy(duration: 0.28)) { toggle() }
                } label: {
                    HStack(spacing: 6) {
                        let stats = TimelineWorkStats(items); let simple = mode == .simple && !running && !stats.sentence.isEmpty
                        Text(simple ? stats.sentence : running ? "Working" : context.isBotThread ? "Worked"
                             : TimelineWorkLabels.worked(running: false, duration: FStyle.duration(durationMs)))
                            .textFont(simple ? .scaled(13) : FStyle.theme == .codex ? TimelineWorkLabels.statusFont(13) : FStyle.body)
                            .foregroundStyle(FStyle.textMuted(scheme)).layoutPriority(1) // No time on a bot's thread, nor while the live line has the timer (#23).
                        if !simple { TimelineWorkSummary(stats: stats) } // icon summary (Claude Code, Codex), as on iPhone
                        Image(systemName: "chevron.right")
                            .glyphFont(10, weight: .semibold)
                            .foregroundStyle(FStyle.textDim(scheme))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                    .lineLimit(1)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            }

            // Collapsed while running, the fold shows nothing more: the inline Working row under the
            // thread already names the current step (issue #9), and the steps show once it is opened.
            if expanded || stepsOnly {
                // La liste dépliée du groupe porte l'aria-label "Tool calls".
                // Contenu sous un filet vertical discret plutôt qu'un trait plein sous chaque pli (même idiome qu'iOS).
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(items) { render($0) }
                }
                .environment(\.timelineLiveStepId, running && items.last?.kind.type == "reasoning" ? items.last?.id : nil)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle().fill(FStyle.divider(scheme)).frame(width: 1)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Tool calls")
            }
        }
    }
}
