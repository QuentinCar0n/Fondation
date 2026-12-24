import SwiftUI
import FondationKit

// [threads-A] Tâches non envoyées de la liste (usePendingNewTasks, ThreadListV2PendingTaskRow,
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
    /// Kept across tries (D4): the same thread id and keys every time, so a create or a send whose
    /// answer was lost is not run twice by the daemon (a new id per try made a new thread each time).
    var threadId: String?
    var createKey: String?
    var runId: String?
    var sendKey: String?
    /// The thread exists on the host: only the message is left to send.
    var created: Bool?
    /// Of a draft, the same until it is empty: the message it becomes carries it (`OutboxMessage.draftIds`, #16).
    var draftId: String?
    var id: String { key }

    /// Première ligne non vide du texte.
    var title: String {
        let line = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        return line.isEmpty ? "New chat" : String(line.prefix(80))
    }
}

@MainActor
@Observable
final class MobilePendingTasks {
    static let shared = MobilePendingTasks()
    private(set) var tasks: [MobilePendingTask] = []
    private(set) var flushing = false
    private let storeKey = "fondation.mobile.pendingTasks"
    /// A file, as the drafts of the other chats: UserDefaults can stop saving without an error (DeviceStore).
    private let disk: DeviceStore

    /// `sent`: drafts whose message the last run of the app wrote in the outbox.
    init(disk: DeviceStore = DeviceStore(), sent: Set<String> = MessageOutbox.shared.draftIdsAtLaunch) {
        self.disk = disk
        tasks = disk.read(storeKey) ?? []
        // A draft whose message is in the outbox: the app was killed between the two writes.
        let left = tasks.filter { $0.draftId.map(sent.contains) == true }
        if !left.isEmpty {
            tasks.removeAll { left.contains($0) }
            for t in left { ComposerDraftStore.shared.artifacts.set(nil, for: MobileVoiceKey.draft(t.projectId)) }
            persist()
        }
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
        disk.write(storeKey, tasks)
    }

    private static func draftKey(_ projectId: String?) -> String { "draft:\(projectId ?? "none")" }
    private static var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// Plus récents d'abord.
    var listed: [MobilePendingTask] { tasks.sorted { $0.updatedAtMs > $1.updatedAtMs } }

    func draftText(projectId: String?) -> String? {
        tasks.first { $0.key == Self.draftKey(projectId) }?.text
    }

    func draftId(projectId: String?) -> String? { tasks.first { $0.key == Self.draftKey(projectId) }?.draftId }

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
            tasks[i].draftId = tasks[i].draftId ?? ComposerDraftStore.newId()
        } else {
            tasks.append(MobilePendingTask(key: key, kind: .draft, projectId: projectId, text: text, updatedAtMs: Self.nowMs,
                                           draftId: ComposerDraftStore.newId()))
        }
        persist()
    }

    @discardableResult
    func enqueue(projectId: String?, text: String, provider: String?, model: String?, runtimeMode: String,
                 useWorktree: Bool, baseBranch: String?) -> String {
        tasks.append(MobilePendingTask(key: "queued:\(UUID().uuidString)", kind: .queued, projectId: projectId, text: text,
                                       provider: provider, model: model, runtimeMode: runtimeMode,
                                       useWorktree: useWorktree, baseBranch: baseBranch, updatedAtMs: Self.nowMs))
        persist()
        return tasks.last?.key ?? ""
    }

    func remove(_ key: String) {
        tasks.removeAll { $0.key == key }
        persist()
    }

    /// The ids of a queued task, made once and saved before the first try.
    func ensureIds(_ key: String) -> MobilePendingTask? {
        guard let i = tasks.firstIndex(where: { $0.key == key }) else { return nil }
        if tasks[i].threadId == nil || tasks[i].createKey == nil || tasks[i].runId == nil || tasks[i].sendKey == nil {
            tasks[i].threadId = tasks[i].threadId ?? "thr_\(UUID().uuidString.prefix(8).lowercased())"
            tasks[i].createKey = tasks[i].createKey ?? MobileThreadOutbox.newIdempotencyKey()
            tasks[i].runId = tasks[i].runId ?? MobileThreadOutbox.newRunId()
            tasks[i].sendKey = tasks[i].sendKey ?? MobileThreadOutbox.newIdempotencyKey()
            persist()
        }
        return tasks[i]
    }

    private func markCreated(_ key: String) {
        guard let i = tasks.firstIndex(where: { $0.key == key }) else { return }
        tasks[i].created = true
        persist()
    }

    /// Envoie la boîte d'envoi : chaque tâche crée son fil puis envoie le message. A task leaves only
    /// once its message got a 2xx (D4), or was refused for good (its text goes to the thread's
    /// composer). Returns true when a task waits for another try (no answer, host busy).
    @discardableResult
    func flush(store: FondationStoreViewModel) async -> Bool {
        guard store.isConnected, !flushing else { return false }
        let queued = tasks.filter { $0.kind == .queued }
        guard !queued.isEmpty else { return false }
        flushing = true
        defer { flushing = false }
        var waiting = false
        for queuedTask in queued {
            guard store.isConnected else { waiting = true; break }
            guard let pid = queuedTask.projectId ?? store.shell?.projects.first?.id,
                  let task = ensureIds(queuedTask.key), let tid = task.threadId else { continue } // deleted meanwhile
            if task.created != true {
                // In the background: sending the outbox never opens the new threads.
                _ = await store.createThread(projectId: pid, title: String(task.title.prefix(60)), provider: task.provider ?? "claude-default",
                                             modelId: task.model, runtimeMode: task.runtimeMode ?? "auto",
                                             useWorktree: task.useWorktree ?? false, baseBranch: task.baseBranch,
                                             threadId: tid, idempotencyKey: task.createKey, select: false)
                switch OutboxSendOutcome.of(status: store.lastCreateThreadStatus) {
                case .retryLater: waiting = true; continue
                case .refused: continue // kept in the list ("Sends on reconnect"), the user can delete it
                case .sent: markCreated(task.key)
                }
            }
            await store.sendTurn(text: task.text, threadId: tid, runtimeMode: task.runtimeMode ?? "auto",
                                 runId: task.runId, idempotencyKey: task.sendKey)
            switch OutboxSendOutcome.of(status: store.lastSendTurnStatus) {
            case .retryLater: waiting = true
            case .refused:
                MobileThreadOutbox.shared.reject(tid, RejectedMessage(text: task.text, reason: store.sendTurnFailure ?? "An error occurred."))
                remove(task.key)
            case .sent: remove(task.key)
            }
        }
        await store.refreshShell()
        return waiting
    }

    /// Flushes now, then every `MobileThreadOutbox.retryEvery` s while a task waits for another try (D10).
    func keepFlushing(store: FondationStoreViewModel) async {
        while !Task.isCancelled {
            guard await flush(store: store) else { return }
            try? await Task.sleep(for: .seconds(MobileThreadOutbox.retryEvery))
        }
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
                Text(task.title).textFont(17, weight: .medium).foregroundStyle(MStyle.fg).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if task.kind == .draft {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.pencil").glyphFont(13, weight: .semibold)
                        Text("Draft").textFont(12, weight: .bold)
                    }
                    .foregroundStyle(MStyle.warning)
                }
            }
            if task.kind == .queued {
                Text("Sends on reconnect").textFont(12).foregroundStyle(MStyle.tertiary)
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
        Text("Unsent").textFont(13, weight: .medium).foregroundStyle(MStyle.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }
}
