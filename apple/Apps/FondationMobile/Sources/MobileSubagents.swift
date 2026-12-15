import SwiftUI
import FondationKit

// Area ios-lists: T3 iOS subagent surfaces.
// - ThreadStatusLine "background" (ThreadDetailScreen.tsx backgroundLine): "Running · <title>" /
//   "Running 2 subagents" at the end of the feed, tap opens Background work, "Stop" stops them.
// - ThreadBackgroundWorkSheet.tsx: "Background work" sheet, one row per subagent ("Open subagent <label>").
// - ProviderSubagentBar.tsx: where the composer stands in a subagent thread, read only, "Open parent".
// Fondation subagents are child threads (`parent_thread_id`, `link_origin` "delegate").

enum MobileSubagents {
    /// Running subagents of `threadId` (T3 pendingBackgroundTasks of kind subagent).
    @MainActor
    static func running(_ store: FondationStoreViewModel, of threadId: String) -> [ThreadSummary] {
        (store.shell?.activeThreads ?? []).filter {
            // [w4] T3 needsUserAction : un sous-agent qui attend une réponse reste dans le travail de fond.
            $0.parentThreadId == threadId && $0.isSideChat != true && isSubagent($0)
                && ($0.runState.isWorking || $0.runState.isAwaitingInput || $0.pendingApprovals > 0)
        }
    }

    static func isSubagent(_ t: ThreadSummary) -> Bool {
        t.parentThreadId != nil && (t.linkOrigin ?? "").hasPrefix("delegate")
    }

    /// presentPendingBackgroundWork: one item names it, several count it.
    static func title(_ items: [ThreadSummary]) -> String {
        if items.count == 1, let only = items.first {
            let label = only.title.trimmingCharacters(in: .whitespaces)
            return label.isEmpty ? "Running a subagent" : "Running · \(label)"
        }
        return "Running \(items.count) subagents"
    }

    /// Opens another thread from inside a thread screen: the native root swaps the pushed thread,
    /// the iPad shell selects it.
    @MainActor
    static func open(_ id: String, store: FondationStoreViewModel, embedded: Bool) {
        // Un appui qui arrête l'inertie du fil n'ouvre pas de thread (bascule involontaire pendant le défilement).
        guard !MobileScrollTapGuard.shared.blocksTap else { return }
        // [ios-screens] iPad : le fil s'ouvre dans l'inspecteur (useOpenThreadInspector, thread-inspector-header.tsx).
        // Seuls les fils enfants (sous-agents, side chats, forks) y vont ; "Open parent" remplace le fil comme avant.
        let isChild = store.shell?.activeThreads.first { $0.id == id }?.parentThreadId != nil
        if embedded && isChild && MobileScreensInspectorThread.shared.open(id) { return }
        store.selectedThreadId = id
        if embedded { NotificationCenter.default.post(name: .mobileReplaceThread, object: id) }
    }
}

/// Suivi du défilement du fil. Sur iOS, un appui qui arrête l'inertie d'une ScrollView SwiftUI déclenche
/// quand même le bouton touché : pendant un défilement vers le bas, un tel appui sur une carte de sous-agent
/// ou "Open thread" remplaçait le thread affiché. Les ouvertures de thread depuis le fil sont ignorées tant
/// que le fil bouge et pendant 0,35 s après son arrêt (T3 : le FlatList annule l'appui qui stoppe le défilement).
@MainActor
final class MobileScrollTapGuard {
    static let shared = MobileScrollTapGuard()
    private var moving = false
    private var lastMotion = Date.distantPast

    func phase(_ old: ScrollPhase, _ new: ScrollPhase) {
        moving = new != .idle
        if old != .idle || new != .idle { lastMotion = Date() }
    }

    var blocksTap: Bool {
        if moving || Date().timeIntervalSince(lastMotion) < 0.35 { return true }
        // Fil UIKit (MobileTimelineCollection) : pas de phase SwiftUI, on lit l'état des UIScrollView visibles.
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let root = scene?.keyWindow else { return false }
        return Self.anyScrolling(root)
    }

    private static func anyScrolling(_ v: UIView) -> Bool {
        if let sv = v as? UIScrollView, sv.isDragging || sv.isDecelerating { return true }
        return v.subviews.contains { anyScrolling($0) }
    }
}

extension Notification.Name {
    /// Object: the thread id that replaces the thread screen on top of the Chats stack.
    static let mobileReplaceThread = Notification.Name("fondation.mobile.replaceThread")
}

/// ThreadStatusLine for running subagents, closing the feed.
struct MobileBackgroundWorkLine: View {
    let store: FondationStoreViewModel
    let threadId: String
    let embedded: Bool
    @State private var sheet = false
    @State private var stopping = false

    var body: some View {
        let items = MobileSubagents.running(store, of: threadId)
        if !items.isEmpty {
            let title = MobileSubagents.title(items)
            HStack(spacing: 6) {
                Button { sheet = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "terminal").font(.system(size: 12))
                        Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    }
                    .foregroundStyle(T3M.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title): \(items.map(\.title).joined(separator: ", "))")
                Text("·").font(.system(size: 12)).foregroundStyle(T3M.muted).accessibilityHidden(true)
                Button { stop(items) } label: {
                    Text(stopping ? "Stopping..." : "Stop").font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.fg)
                }
                .buttonStyle(.plain)
                .disabled(stopping)
                .opacity(stopping ? 0.5 : 1)
                .accessibilityLabel("Stop background work")
            }
            .padding(.horizontal, 4).padding(.vertical, 4)
            .sheet(isPresented: $sheet) {
                MobileBackgroundWorkSheet(store: store, threadId: threadId) { id in
                    sheet = false
                    MobileSubagents.open(id, store: store, embedded: embedded)
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    private func stop(_ items: [ThreadSummary]) {
        stopping = true
        Task {
            for t in items { await store.cancelRun(threadId: t.id) }
            stopping = false
        }
    }
}

/// ThreadBackgroundWorkSheet: "Background work", rows person.2 + label + "Subagent" + chevron.
struct MobileBackgroundWorkSheet: View {
    let store: FondationStoreViewModel
    let threadId: String
    let onOpen: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let items = MobileSubagents.running(store, of: threadId)
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    if items.isEmpty {
                        Text("Nothing running in the background.")
                            .font(.system(size: 14)).foregroundStyle(T3M.muted)
                            .frame(maxWidth: .infinity).padding(.top, 24)
                    }
                    if !items.isEmpty {
                        // [w4] T3 ThreadBackgroundWorkSheet : section « Subagents ».
                        Text("Subagents").font(.system(size: 14, weight: .bold)).foregroundStyle(T3M.fg)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                            .accessibilityAddTraits(.isHeader)
                    }
                    ForEach(items) { t in
                        // [w4] T3 : demande ouverte dans le sous-agent (« Open approval » / « Open question »),
                        // titre « Waiting on you · <demande> ».
                        let request: String? = t.pendingApprovals > 0 ? "Open approval" : t.runState.isAwaitingInput ? "Open question" : nil
                        Button { onOpen(t.id) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: request != nil ? "person.crop.circle.badge.exclamationmark" : "person.2")
                                    .font(.system(size: 15)).foregroundStyle(request != nil ? T3M.warning : T3M.muted)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(request.map { "Waiting on you · \($0)" } ?? t.title)
                                        .font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(2)
                                    Text(request ?? "Subagent").font(.system(size: 12)).foregroundStyle(request != nil ? T3M.warning : T3M.muted)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(T3M.chevron)
                            }
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) { Rectangle().fill(T3M.border).frame(height: 1) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open subagent \(t.title)")
                    }
                }
                .padding(.horizontal, 20)
            }
            .navigationTitle("Background work")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// ProviderSubagentBar: provider icon, model label, status ("Working 2m", "Completed in 1m"), then "Open parent".
struct MobileSubagentBar: View {
    let store: FondationStoreViewModel
    let thread: ThreadSummary
    let embedded: Bool
    @State private var inspecting = false

    private var modelLabel: String {
        if let m = thread.modelId, !m.isEmpty { return m }
        return store.providers.first { $0.instanceId == thread.providerInstanceId }?.label ?? thread.providerInstanceId
    }

    private func status(now: Date) -> String {
        let s = thread.runState
        let elapsed: String? = s.startedAtMs.map { T3.duration(max(1000, Int64(now.timeIntervalSince1970 * 1000) - $0)) }
        switch s.kind {
        case "starting", "running", "compacting", "awaiting_checkpoint": return elapsed.map { "Working \($0)" } ?? "Working"
        case "awaiting_input", "awaiting_approval": return "Waiting"
        case "completed": return s.durationMs.map { "Completed in \(T3.duration(Int64($0)))" } ?? "Completed"
        case "failed", "error": return "Failed"
        case "cancelled", "interrupted": return "Cancelled"
        default: return "Idle"
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: thread.runState.isWorking ? 1 : 3600)) { ctx in
            let statusText = status(now: ctx.date)
            let statusLabel = thread.runState.isWorking ? "Working" : statusText
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        MobileProviderLogo(provider: thread.providerInstanceId, size: 16)
                        Text(modelLabel).font(.system(size: 14, weight: .bold)).foregroundStyle(T3M.fg).lineLimit(1)
                    }
                    Text(statusText).font(.system(size: 12)).monospacedDigit().foregroundStyle(T3M.muted).lineLimit(1)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(modelLabel) subagent, \(statusLabel). It runs on its own and cannot take messages.")
                Spacer(minLength: 8)
                // [threads-B] ProviderSubagentBar "Work": NativeChildWorkSheet (read-only work of this agent's subagents).
                Button { inspecting = true } label: {
                    Text("Work").font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
                        .padding(.horizontal, 16).frame(height: 44)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .sheet(isPresented: $inspecting) {
                    MobileThreadBNativeChildWorkSheet(store: store, threadId: thread.id).presentationDetents([.medium, .large])
                }
                if let pid = thread.parentThreadId {
                    Button { MobileSubagents.open(pid, store: store, embedded: embedded) } label: {
                        Text("Open parent").font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.fg)
                            .padding(.horizontal, 16).frame(height: 44)
                            .background(Capsule().fill(Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 31, style: .continuous).fill(T3M.groupedCard))
            .overlay(RoundedRectangle(cornerRadius: 31, style: .continuous).stroke(T3M.borderSubtle, lineWidth: 1))
        }
    }
}
