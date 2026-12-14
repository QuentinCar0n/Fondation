import SwiftUI
import UIKit
import FondationKit

// [ios-thread] Objectif d'un fil (T3 apps/mobile/src/features/threads) :
// - floating-working-control.tsx, statut "goal" : pilule flottante au-dessus du composer, icône target,
//   « <titre> · <usage> · <objectif> » sur une ligne, accessibilityHint « Shows the goal objective and usage »,
//   actions « Resume » (Resume goal) et « Clear » (Clear goal) ; l'appui ouvre la feuille.
// - ThreadGoalSheet.tsx : titre = statut, sections « Goal objective » et « Usage » (chart.bar.xaxis),
//   « Copy goal », « Resume goal », « Clear goal » (rouge).
// - ThreadDetailScreen.tsx : échec = alerte « Could not update goal ».
// Démon : GET / POST /api/threads/{id}/goal (crates/fondation-remote/src/thread_goals.rs) ; le titre et
// l'usage viennent du démon (même règle que presentProviderGoal), comme les droits Resume / Clear.

struct MobileThreadGoal: Decodable, Equatable {
    let objective: String
    let status: String
}

struct MobileThreadGoalView: Decodable, Equatable {
    let goal: MobileThreadGoal?
    let title: String?
    let usage: String?
    let canClear: Bool
    let canResume: Bool
    enum CodingKeys: String, CodingKey {
        case goal, title, usage
        case canClear = "can_clear"
        case canResume = "can_resume"
    }
}

@MainActor
@Observable
final class MobileThreadGoalStore {
    static let shared = MobileThreadGoalStore()
    var views: [String: MobileThreadGoalView] = [:]
    var pending: Set<String> = []

    func refresh(_ store: FondationStoreViewModel, threadId: String) async {
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/goal")
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let v = try? JSONDecoder().decode(MobileThreadGoalView.self, from: data) else { return }
        if views[threadId] != v { views[threadId] = v }
    }

    /// `/goal resume` ou `/goal clear` (T3 runGoalCommand). Alerte « Could not update goal » en cas d'échec.
    func run(_ store: FondationStoreViewModel, threadId: String, command: String) async {
        guard !pending.contains(threadId) else { return }
        pending.insert(threadId)
        defer { pending.remove(threadId) }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/threads/\(threadId)/goal"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["command": command])
        let result = try? await URLSession.shared.data(for: req)
        let code = (result?.1 as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(code), let data = result?.0,
           let v = try? JSONDecoder().decode(MobileThreadGoalView.self, from: data) {
            views[threadId] = v
            await store.refreshShell()
            return
        }
        let text = result.flatMap { String(data: $0.0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        MobileThreadPRLinks.alert("Could not update goal", text.isEmpty ? "Try again." : text)
    }
}

/// Pilule « goal » de floating-working-control.tsx.
struct MobileThreadGoalPill: View {
    let store: FondationStoreViewModel
    let thread: ThreadSummary
    @State private var goals = MobileThreadGoalStore.shared
    @State private var stop = MobileStopState.shared
    @State private var piStatus = MobileThreadAPiStatusStore.shared // [threads-A]
    @State private var sheetOpen = false

    var body: some View {
        VStack(spacing: 0) {
            // T3 : le statut d'arrêt passe avant l'objectif.
            if stop.requestedAt[thread.id] == nil, let v = goals.views[thread.id], let goal = v.goal, let title = v.title {
                pill(v, goal: goal, title: title)
            } else if !thread.runState.isWorking, let pi = piStatus.label(thread.id) {
                // [threads-A] T3 floatingStatus kind "extension": Pi status alone on a ready thread.
                MobileThreadAPiStatusPill(threadId: thread.id, label: pi)
            }
        }
        .task(id: "\(thread.id)|\(thread.runState.isWorking)") {
            while !Task.isCancelled {
                await goals.refresh(store, threadId: thread.id)
                await piStatus.refresh(store, threadId: thread.id)
                try? await Task.sleep(for: .seconds(4))
            }
        }
        .sheet(isPresented: $sheetOpen) {
            MobileThreadGoalSheet(store: store, threadId: thread.id)
                .presentationDetents([.medium, .large])
        }
    }

    private func pill(_ v: MobileThreadGoalView, goal: MobileThreadGoal, title: String) -> some View {
        let objective = goal.objective.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let busy = goals.pending.contains(thread.id)
        let label = v.usage.map { "\(title), \($0): \(goal.objective)" } ?? "\(title): \(goal.objective)"
        return HStack(spacing: 8) {
            Button { sheetOpen = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "target").font(.system(size: 13)).foregroundStyle(T3M.fg)
                    (Text(title).foregroundStyle(T3M.fg)
                        + Text(v.usage.map { " · \($0)" } ?? "").foregroundStyle(T3M.muted)
                        + Text(objective.isEmpty ? "" : " · \(objective)").font(.system(size: 12)).foregroundStyle(T3M.muted))
                        .font(.system(size: 12, weight: .medium)).monospacedDigit().lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityHint("Shows the goal objective and usage")
            if let pi = piStatus.label(thread.id) { MobileThreadAPiStatusButton(threadId: thread.id, label: pi) } // [threads-A]
            if v.canResume { action("Resume", a11y: "Resume goal", command: "resume", disabled: busy) }
            if v.canClear { action("Clear", a11y: "Clear goal", command: "clear", disabled: busy) }
        }
        .padding(.horizontal, 14).frame(height: 44)
        .background(.regularMaterial, in: Capsule())
        .accessibilityElement(children: .contain)
    }

    private func action(_ title: String, a11y: String, command: String, disabled: Bool) -> some View {
        Button {
            Task { await goals.run(store, threadId: thread.id, command: command) }
        } label: {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.fg)
                .padding(.horizontal, 10).frame(height: 28)
                .background(T3M.groupedCard, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(a11y)
    }
}

/// T3 `ThreadGoalSheet`.
struct MobileThreadGoalSheet: View {
    let store: FondationStoreViewModel
    let threadId: String
    @Environment(\.dismiss) private var dismiss
    @State private var goals = MobileThreadGoalStore.shared

    var body: some View {
        let v = goals.views[threadId]
        let disabled = goals.pending.contains(threadId)
        NavigationStack {
            List {
                if let v, let goal = v.goal {
                    Section("Goal objective") {
                        Text(goal.objective).font(.system(size: 16)).foregroundStyle(T3M.fg).textSelection(.enabled)
                    }
                    if let usage = v.usage {
                        Section("Usage") {
                            HStack(spacing: 10) {
                                Image(systemName: "chart.bar.xaxis").font(.system(size: 15)).foregroundStyle(T3M.muted)
                                Text(usage).font(.system(size: 16)).monospacedDigit().foregroundStyle(T3M.fg).textSelection(.enabled)
                            }
                        }
                    }
                    Section {
                        Button {
                            UIPasteboard.general.string = goal.objective
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: { Label("Copy goal", systemImage: "doc.on.doc").foregroundStyle(T3M.fg) }
                        if v.canResume {
                            Button {
                                dismiss()
                                Task { await goals.run(store, threadId: threadId, command: "resume") }
                            } label: { Label("Resume goal", systemImage: "play").foregroundStyle(T3M.fg) }
                            .disabled(disabled)
                        }
                        if v.canClear {
                            Button(role: .destructive) {
                                dismiss()
                                Task { await goals.run(store, threadId: threadId, command: "clear") }
                            } label: { Label("Clear goal", systemImage: "trash").foregroundStyle(T3M.danger) }
                            .disabled(disabled)
                        }
                    }
                }
            }
            .navigationTitle(v?.title ?? "Goal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
    }
}
