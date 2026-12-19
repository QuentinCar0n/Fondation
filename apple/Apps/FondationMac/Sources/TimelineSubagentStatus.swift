import FondationKit
import SwiftUI

// Timeline pieces of the Mac thread view (T3 ReadOnlyThreadTimeline):
// - divider at the top of a subagent's thread: "Subagent of" + parent title, or "<title> on <environment>"
//   when the parent runs on a linked environment;
// - divider where a thread moved from another machine arrives: "Thread moved from" + machine, or
//   "Thread moved" + "from another machine" (GET /api/threads/{id}/handoff, `arrival`,
//   crates/fondation-remote/src/thread_handoff.rs);
// - subagent status labels ("Idle · resumable") and elapsed times ("12m", "1h 05m").

/// T3 elapsed time (`h_`): "42s", "12m", "1h 05m", "11h".
enum ElapsedFormat {
    static func short(seconds raw: Int) -> String {
        let s = max(0, raw)
        if s < 60 { return "\(s)s" }
        let minutes = s / 60
        if minutes < 60 { return "\(minutes)m" }
        if minutes >= 600 { return "\(minutes / 60)h" }
        let hours = minutes / 60
        return "\(hours)h \(String(format: "%02d", minutes % 60))m"
    }

    static func since(ms: Int64?, now: Date) -> String? {
        guard let ms else { return nil }
        return short(seconds: Int(now.timeIntervalSince1970 - Double(ms) / 1000))
    }
}

/// T3 subagent status (`ReadOnlyThreadTimeline` subagent rows): Working, Waiting, Idle · resumable, Completed, Failed.
enum SubagentStatus {
    static func label(_ t: ThreadSummary, now: Date) -> String {
        let run = t.runState
        if run.isWorking { return ElapsedFormat.since(ms: run.startedAtMs, now: now).map { "Working \($0)" } ?? "Working" }
        if run.isAwaitingInput { return "Waiting" }
        switch run.kind {
        case "failed": return "Failed"
        case "completed": return t.settledAtMs == nil ? "Idle · resumable" : "Completed"
        case "idle", "cancelled": return "Idle · resumable"
        default: return t.settledAtMs == nil ? "Idle · resumable" : "Completed"
        }
    }

    /// T3 sr-only status of a subagent: "<model>, <effort> subagent: <status>".
    static func accessibility(_ t: ThreadSummary, now: Date) -> String {
        "\(t.modelId ?? t.title) subagent: \(label(t, now: now))"
    }

    /// T3 header count: "1 subagent running", "0 subagents running".
    static func runningCount(_ children: [ThreadSummary]) -> String {
        let n = children.filter { $0.runState.isWorking }.count
        return n == 1 ? "\(n) subagent running" : "\(n) subagents running"
    }
}

/// Where a moved thread arrived (`Arrival` of the daemon's handoff state).
struct ThreadArrival: Decodable, Equatable {
    let fromEnvironmentId: String
    let fromLabel: String
    let afterOrdinal: UInt64
    enum CodingKeys: String, CodingKey {
        case fromEnvironmentId = "from_environment_id", fromLabel = "from_label", afterOrdinal = "after_ordinal"
    }
}

/// Arrival per thread, read once per thread shown.
@MainActor
@Observable
final class ThreadArrivals {
    static let shared = ThreadArrivals()
    private(set) var byThread: [String: ThreadArrival] = [:]
    @ObservationIgnored private var asked: Set<String> = []

    func load(threadId: String, base: URL) async {
        guard !asked.contains(threadId) else { return }
        asked.insert(threadId)
        struct State: Decodable { let arrival: ThreadArrival? }
        guard let (d, r) = try? await DaemonClient.shared.data(from: base.appendingPathComponent("api/threads/\(threadId)/handoff")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let st = try? JSONDecoder().decode(State.self, from: d), let a = st.arrival else { return }
        byThread[threadId] = a
    }
}

/// Divider row of the timeline (T3 thread dividers): label, then a detail that may open something.
struct TimelineDividerRow: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    let detail: String
    var icon = "arrow.turn.down.right"
    var onOpen: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(T3.fg(scheme).opacity(0.08)).frame(height: 1)
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 10))
                Text(label).font(.system(size: 12))
                if let onOpen {
                    Button(detail, action: onOpen).buttonStyle(.plain).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(T3.fg(scheme)).lineLimit(1)
                } else {
                    Text(detail).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                }
            }
            .foregroundStyle(T3.fgMuted(scheme))
            .fixedSize()
            Rectangle().fill(T3.fg(scheme).opacity(0.08)).frame(height: 1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label) \(detail)")
    }
}

/// "Subagent of <parent>" at the top of a subagent thread.
struct SubagentLineageDivider: View {
    let store: FondationStoreViewModel
    let thread: ThreadSummary

    private var parent: ThreadSummary? {
        guard let pid = thread.parentThreadId else { return nil }
        return (store.shell?.activeThreads ?? []).first { $0.id == pid } ?? store.settledThreads.first { $0.id == pid }
    }

    var body: some View {
        if thread.parentThreadId != nil, thread.isSideChat != true, thread.linkOrigin != "fork", let p = parent {
            let env = ThreadLinkBadge.label(for: p.linkOrigin)
            TimelineDividerRow(label: "Subagent of", detail: env.map { "\(p.title) on \($0)" } ?? p.title) {
                Task { await store.loadThread(p.id) }
            }
        }
    }
}

/// "Thread moved from <machine>" before the first item that follows the imported messages.
struct ThreadMovedDivider: View {
    let arrival: ThreadArrival

    var body: some View {
        let label = arrival.fromLabel.trimmingCharacters(in: .whitespaces)
        TimelineDividerRow(label: label.isEmpty ? "Thread moved" : "Thread moved from",
                           detail: label.isEmpty ? "from another machine" : label,
                           icon: "arrow.right.arrow.left")
    }
}

/// Plan actions ▸ "Save to workspace": writes the plan, then says why when the daemon refuses
/// (T3 "Could not save plan" / "An error occurred while saving.").
@MainActor
enum PlanWorkspaceSave {
    static func save(store: FondationStoreViewModel, projectId: String, path: String, content: String) async {
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/projects/\(projectId)/file"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path, "content": content])
        let result = try? await DaemonClient.shared.data(for: req)
        let code = (result?.1 as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let text = result.flatMap { String(data: $0.0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            ToastCenter.shared.show(.error, "Could not save plan", description: text.isEmpty ? "An error occurred while saving." : text)
            return
        }
        ToastCenter.shared.show(.success, "Plan saved", description: path)
        if let tid = store.selectedThreadId { await store.refreshDiff(threadId: tid) }
    }
}
