import SwiftUI
import FondationKit

// [threads-A] Tâches non envoyées de la liste (T3 usePendingNewTasks, ThreadListV2PendingTaskRow,
// usePendingTaskListActions) : brouillons de nouveau fil gardés sur l'appareil (badge « Draft »,
// « Discard <titre> ») et nouveaux fils envoyés hors ligne (« Sends on reconnect », « Delete <titre> »).
// La boîte d'envoi part dès que l'environnement répond.

struct MobilePendingTask: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case draft, queued }
    let key: String
    let kind: Kind
    let projectId: String?
    var text: String
    var provider: String?
    var model: String?
    var runtimeMode: String?
    var useWorktree: Bool?
    var baseBranch: String?
    var updatedAtMs: Int64
    var id: String { key }

    /// Première ligne non vide du texte (T3 pendingTask.title).
    var title: String {
        let line = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        return line.isEmpty ? "New task" : String(line.prefix(80))
    }
}

@MainActor
@Observable
final class MobilePendingTasks {
    static let shared = MobilePendingTasks()
    private(set) var tasks: [MobilePendingTask] = []
    private(set) var flushing = false
    private let storeKey = "fondation.mobile.pendingTasks"

    init() {
        if let data = UserDefaults.standard.data(forKey: storeKey),
           let list = try? JSONDecoder().decode([MobilePendingTask].self, from: data) { tasks = list }
        #if DEBUG
        // Test hooks: seed a draft or a queued task without a real offline send.
        if let t = UserDefaults.standard.string(forKey: "FONDATION_TEST_PENDING_DRAFT"), !t.isEmpty {
            saveDraft(projectId: UserDefaults.standard.string(forKey: "FONDATION_PROJECT"), text: t)
        }
        if let t = UserDefaults.standard.string(forKey: "FONDATION_TEST_PENDING_QUEUED"), !t.isEmpty,
           !tasks.contains(where: { $0.kind == .queued && $0.text == t }) {
            enqueue(projectId: UserDefaults.standard.string(forKey: "FONDATION_PROJECT"), text: t, provider: nil, model: nil,
                    runtimeMode: "auto", useWorktree: false, baseBranch: nil)
        }
        #endif
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(tasks) { UserDefaults.standard.set(data, forKey: storeKey) }
    }

    private static func draftKey(_ projectId: String?) -> String { "draft:\(projectId ?? "none")" }
    private static var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// Plus récents d'abord.
    var listed: [MobilePendingTask] { tasks.sorted { $0.updatedAtMs > $1.updatedAtMs } }

    func draftText(projectId: String?) -> String? {
        tasks.first { $0.key == Self.draftKey(projectId) }?.text
    }

    /// Texte du composer d'un nouveau fil : gardé tant qu'il n'est pas vide.
    func saveDraft(projectId: String?, text: String) {
        let key = Self.draftKey(projectId)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard tasks.contains(where: { $0.key == key }) else { return }
            tasks.removeAll { $0.key == key }
        } else if let i = tasks.firstIndex(where: { $0.key == key }) {
            guard tasks[i].text != text else { return }
            tasks[i].text = text
            tasks[i].updatedAtMs = Self.nowMs
        } else {
            tasks.append(MobilePendingTask(key: key, kind: .draft, projectId: projectId, text: text, updatedAtMs: Self.nowMs))
        }
        persist()
    }

    func enqueue(projectId: String?, text: String, provider: String?, model: String?, runtimeMode: String,
                 useWorktree: Bool, baseBranch: String?) {
        tasks.append(MobilePendingTask(key: "queued:\(UUID().uuidString)", kind: .queued, projectId: projectId, text: text,
                                       provider: provider, model: model, runtimeMode: runtimeMode,
                                       useWorktree: useWorktree, baseBranch: baseBranch, updatedAtMs: Self.nowMs))
        persist()
    }

    func remove(_ key: String) {
        tasks.removeAll { $0.key == key }
        persist()
    }

    /// Envoie la boîte d'envoi : chaque tâche crée son fil puis envoie le message ; un refus la garde.
    func flush(store: FondationStoreViewModel) async {
        guard store.isConnected, !flushing else { return }
        let queued = tasks.filter { $0.kind == .queued }
        guard !queued.isEmpty else { return }
        flushing = true
        defer { flushing = false }
        for task in queued {
            guard let pid = task.projectId ?? store.shell?.projects.first?.id else { continue }
            let tid = await store.createThread(projectId: pid, title: String(task.title.prefix(60)), provider: task.provider ?? "claude-default",
                                               modelId: task.model, runtimeMode: task.runtimeMode ?? "auto",
                                               useWorktree: task.useWorktree ?? false, baseBranch: task.baseBranch)
            if store.createThreadFailure != nil || tid.isEmpty { continue }
            await store.sendTurn(text: task.text, threadId: tid, runtimeMode: task.runtimeMode ?? "auto")
            remove(task.key)
        }
        await store.refreshShell()
    }
}

/// Ligne d'une tâche non envoyée (ThreadListV2PendingTaskRow) : titre, badge « Draft » ou « Sends on reconnect ».
struct MobilePendingTaskRow: View {
    let task: MobilePendingTask
    let projectName: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Group {
                    if let pid = task.projectId, let name = projectName { MobileScreensProjectIcon(projectId: pid, name: name, size: 20) }
                    else { NoProjectGlyph(size: 20) }
                }
                .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 5 }
                Text(task.title).font(.system(size: 17, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if task.kind == .draft {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.pencil").font(.system(size: 13, weight: .semibold))
                        Text("Draft").font(.system(size: 12, weight: .bold))
                    }
                    .foregroundStyle(T3M.warning)
                }
            }
            if task.kind == .queued {
                Text("Sends on reconnect").font(.system(size: 12)).foregroundStyle(T3M.tertiary)
                    .padding(.leading, 28)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Séparateur « Unsent » au-dessus des tâches (ThreadListV2SectionDivider).
struct MobilePendingDivider: View {
    var body: some View {
        Text("Unsent").font(.system(size: 13, weight: .medium)).foregroundStyle(T3M.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }
}
