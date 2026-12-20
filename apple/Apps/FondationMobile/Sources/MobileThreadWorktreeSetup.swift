import SwiftUI
import FondationKit

/// Carte iOS `WorktreeSetupHeaderCard` (apps/mobile/src/features/threads/worktree-setup-card.tsx) :
/// en-tête (libellé, durée, "Details ›") puis les étapes compactes. Les actions "Cancel setup" et
/// "Work locally" vivent dans la feuille "Worktree setup", jamais sur la carte :
/// la rangée inline de la carte Mac tronquait les libellés sur un écran de téléphone.
struct MobileThreadWorktreeSetupCard: View {
    let snapshot: WorktreeSetupSnapshot
    var onCancel: (() -> Void)?
    var onWorkLocally: (() -> Void)?
    @State private var detailsOpen = false

    private var running: Bool { snapshot.phase == "running" }
    private var failed: Bool { snapshot.phase == "failed" || snapshot.stages.contains { $0.status == "failed" } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(snapshot.headline)
                    .font(.scaled(15))
                    .foregroundStyle(failed ? MStyle.danger : MStyle.muted)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    if let e = MobileWorktreeSetupClock.elapsed(snapshot, now: ctx.date) {
                        Text(e).font(.scaled(11).monospacedDigit()).foregroundStyle(MStyle.muted)
                    }
                }
                Button { detailsOpen = true } label: {
                    HStack(spacing: 4) {
                        if failed {
                            Image(systemName: "exclamationmark.circle").font(.scaled(12)).foregroundStyle(MStyle.danger)
                        }
                        Text("Details").font(.scaled(11)).foregroundStyle(MStyle.muted).lineLimit(1)
                        Image(systemName: "chevron.right").font(.scaled(10)).foregroundStyle(MStyle.chevron)
                    }
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Worktree setup details")
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 4)
            .overlay(alignment: .bottom) { Rectangle().fill(MStyle.border).frame(height: 1) }
            VStack(spacing: 0) {
                ForEach(snapshot.stages.filter { $0.id != "agent" }) { st in
                    MobileWorktreeStageRow(stage: st, scriptName: snapshot.setupScriptName, compact: true)
                }
            }
            .padding(.top, 4).padding(.bottom, 8)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Worktree setup")
        .sheet(isPresented: $detailsOpen) {
            MobileWorktreeSetupSheet(snapshot: snapshot, onCancel: onCancel, onWorkLocally: onWorkLocally)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}

/// `SetupDetailsSheet` : étapes, sortie du script, erreur, puis "Cancel setup" (danger) et "Work locally" (secondaire).
struct MobileWorktreeSetupSheet: View {
    let snapshot: WorktreeSetupSnapshot
    var onCancel: (() -> Void)?
    var onWorkLocally: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(snapshot.stages.filter { $0.id != "agent" }) { st in
                        MobileWorktreeStageRow(stage: st, scriptName: snapshot.setupScriptName, compact: false)
                        if st.id == "setup-script", st.status == "running" || st.status == "failed" || !st.tail.isEmpty {
                            tail(st.tail, failed: st.status == "failed")
                        }
                    }
                    if snapshot.phase == "failed", let e = snapshot.error {
                        Text(e).font(.scaled(12)).foregroundStyle(MStyle.danger)
                            .textSelection(.enabled)
                            .padding(.leading, 32).padding(.top, 8)
                    }
                    if snapshot.phase == "running", onCancel != nil || onWorkLocally != nil {
                        HStack(spacing: 16) {
                            Spacer(minLength: 0)
                            if let onCancel {
                                pill("Cancel setup", fg: MStyle.danger, bg: MStyle.danger.opacity(0.14)) { dismiss(); onCancel() }
                                    .accessibilityLabel("Cancel worktree setup")
                            }
                            if let onWorkLocally {
                                pill("Work locally", fg: MStyle.fg, bg: MStyle.groupedCard) { dismiss(); onWorkLocally() }
                            }
                        }
                        .padding(.top, 4)
                        .overlay(alignment: .top) { Rectangle().fill(MStyle.border).frame(height: 1) }
                        .padding(.top, 12)
                    }
                }
                .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 20)
            }
            .navigationTitle("Worktree setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
    }

    /// `Button` : pilule pleine, hauteur 44, libellé jamais tronqué en largeur naturelle.
    private func pill(_ title: String, fg: Color, bg: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.scaled(16, weight: .medium)).foregroundStyle(fg)
                .fixedSize()
                .padding(.horizontal, 24).frame(minHeight: 44)
                .background(bg, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// `OutputTail` : 4 lignes Menlo, la dernière en bas.
    private func tail(_ lines: [String], failed: Bool) -> some View {
        let last = Array(lines.suffix(4))
        let slots = Array(repeating: "\u{00a0}", count: 4 - last.count) + last
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(slots.enumerated()), id: \.offset) { _, line in
                Text(line).font(.custom("Menlo", size: 11)).lineLimit(1).frame(height: 20)
            }
        }
        .foregroundStyle(failed ? MStyle.danger : MStyle.muted)
        .textSelection(.enabled)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(failed ? MStyle.danger.opacity(0.1) : MStyle.card, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(failed ? MStyle.danger.opacity(0.4) : MStyle.border))
        .padding(.leading, 32).padding(.bottom, 8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Setup script output")
    }
}

/// `StageRow`.
struct MobileWorktreeStageRow: View {
    let stage: WorktreeSetupSnapshot.Stage
    let scriptName: String?
    let compact: Bool

    var body: some View {
        let label = stage.id == "setup-script" ? (scriptName ?? stage.label) : stage.label
        let detail: String? = stage.status == "pending" ? nil : (stage.status == "skipped" ? (stage.detail ?? "skipped") : stage.detail)
        HStack(spacing: 8) {
            Group {
                if stage.status == "running" {
                    ProgressView().controlSize(.small).scaleEffect(0.75)
                } else {
                    Image(systemName: Self.icon(stage.status)).font(.scaled(13))
                        .foregroundStyle(stage.status == "failed" ? MStyle.danger : stage.status == "warning" ? MStyle.warning : MStyle.muted)
                }
            }
            .frame(width: 24)
            Text(label).font(.scaled(15)).lineLimit(1)
                .foregroundStyle(stage.status == "failed" ? MStyle.danger : MStyle.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let detail { Text(detail).font(.scaled(11)).foregroundStyle(MStyle.muted).lineLimit(1) }
        }
        .frame(minHeight: compact ? 32 : 44)
        .opacity(stage.status == "pending" ? 0.4 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label), \(stage.status)")
    }

    static func icon(_ status: String) -> String {
        switch status {
        case "done": "checkmark"
        case "skipped": "minus"
        case "failed": "xmark"
        case "warning": "exclamationmark.triangle"
        case "running": "clock"
        default: "circle"
        }
    }
}

/// `formatDuration` (packages/shared/src/orchestrationTiming.ts).
enum MobileWorktreeSetupClock {
    static func elapsed(_ s: WorktreeSetupSnapshot, now: Date) -> String? {
        guard let start = s.startedAtMs else { return nil }
        let end = s.endedAtMs ?? Int64(now.timeIntervalSince1970 * 1000)
        return format(Double(max(0, end - start)))
    }

    static func format(_ ms: Double) -> String {
        if ms < 1_000 { return "\(max(1, Int(ms.rounded())))ms" }
        if ms < 10_000 { return String(format: "%gs", (ms / 100).rounded() / 10) }
        let total = Int((ms / 1_000).rounded())
        if total < 60 { return "\(total)s" }
        let h = total / 3_600, m = (total % 3_600) / 60, sec = total % 60
        var parts: [String] = []
        if h > 0 { parts.append("\(h)h") }
        if m > 0 { parts.append("\(m)m") }
        if sec > 0 || m > 0 { parts.append("\(sec)s") }
        return parts.joined(separator: " ")
    }
}
