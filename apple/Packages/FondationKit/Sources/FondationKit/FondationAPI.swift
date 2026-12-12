import Foundation
import Observation

/// Complete real-time client store for Fondation Ultra (macOS, iOS, iPadOS).
/// Hydrates on frame 0 from local disk cache, then maintains a persistent `/ws-json` push stream
/// receiving instant `EventDelta`, `TerminalGridDiff`, and `CommandOutputChunk` frames.
@Observable
@MainActor
public final class FondationStoreViewModel {
    public var baseURL: URL
    public var shell: ShellSnapshot?
    public var settledThreads: [ThreadSummary] = []
    public var selectedThreadId: String?
    public var currentPage: TimelinePage?
    public var sideChatThreadId: String?
    public var sideChatPage: TimelinePage?
    public var currentDiffs: [DiffFile] = []
    public var viewedFiles: Set<String> = []
    public var searchResults: [SearchHit] = []
    public var providers: [ProviderInstanceStatus] = []
    public var settings: ServerSettings?
    public var mcpServers: [McpServerConfig] = []
    public var schedules: [ScheduledTask] = []
    public var peers: [PeerLink] = []
    public var diagnostics: DiagnosticsReport?
    public var devices: [DeviceInfo] = []
    public var previewTabs: [PreviewTabInfo] = []
    public var pairingInfo: PairingResponse?

    // Project / Workspace live inspector state
    public var currentDirPath: String = ""
    public var fileEntries: [FileEntry] = []
    public var selectedFileContent: FileContent?
    public var fileSearchHits: [ContentSearchMatch] = []
    public var gitStatus: GitStatusInfo?
    public var gitRefs: [GitBranchRef] = []
    public var gitCommits: [GitCommitInfo] = []
    public var worktrees: [WorktreeInfo] = []
    public var pullRequests: [PullRequestSummary] = []
    public var selectedPrDetail: PullRequestDetail?
    public var issues: [IssueSummary] = []
    public var pendingHookApproval: (projectId: String, digest: String, hooks: [String])?

    // Live PTY & Command Output streaming state
    public var terminalSnapshots: [String: TerminalSnapshot] = [:]
    public var commandOutputs: [String: String] = [:]

    // Connection state
    public var isConnected: Bool = false
    public var isRealtimeStreaming: Bool = false
    public var lastError: String?

    private let session: URLSession
    private let cacheURL: URL
    private var wsTask: URLSessionWebSocketTask?
    private var syncLoopTask: Task<Void, Never>?

    public init(baseURL: URL = URL(string: "http://127.0.0.1:7433")!) {
        self.baseURL = baseURL
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        self.session = URLSession(configuration: cfg)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheURL = caches.appendingPathComponent("fondation-shell-cache-v2.json")

        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? JSONDecoder().decode(ShellSnapshot.self, from: data) {
            self.shell = cached
            self.selectedThreadId = cached.activeThreads.first(where: { $0.isSideChat != true })?.id
        }
    }

    public var activeProject: Project? {
        guard let shell else { return nil }
        if let tid = selectedThreadId,
           let thr = shell.activeThreads.first(where: { $0.id == tid }),
           let proj = shell.projects.first(where: { $0.id == thr.projectId }) {
            return proj
        }
        return shell.projects.first
    }

    public var selectedThread: ThreadSummary? {
        if let p = currentPage?.thread, p.id == selectedThreadId { return p }
        return shell?.activeThreads.first(where: { $0.id == selectedThreadId })
    }

    // ── Real-Time WebSocket Lifecycle (Zero Polling) ──

    public func startSync() {
        syncLoopTask?.cancel()
        syncLoopTask = Task { [weak self] in
            var backoffMs: UInt64 = 400
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshAllInitial()
                if self.isConnected {
                    backoffMs = 400
                    await self.runWebSocketLoop()
                }
                self.isRealtimeStreaming = false
                try? await Task.sleep(for: .milliseconds(backoffMs))
                backoffMs = min(backoffMs * 2, 5000)
            }
        }
    }

    public func stopSync() {
        syncLoopTask?.cancel()
        syncLoopTask = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        isRealtimeStreaming = false
    }

    public func reconnect(to newURL: URL) {
        baseURL = newURL
        stopSync()
        startSync()
    }

    private func refreshAllInitial() async {
        await refreshShell()
        guard isConnected else { return }
        async let p: () = refreshProviders()
        async let s: () = refreshSettings()
        _ = await (p, s)
        if let tid = selectedThreadId {
            await loadThread(tid)
        }
        if let pid = activeProject?.id {
            await refreshProjectContext(projectId: pid)
        }
    }

    private func runWebSocketLoop() async {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return }
        comps.scheme = (baseURL.scheme == "https") ? "wss" : "ws"
        comps.path = "/ws-json"
        guard let wsURL = comps.url else { return }

        let task = session.webSocketTask(with: wsURL)
        self.wsTask = task
        task.resume()
        self.isRealtimeStreaming = true

        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                switch message {
                case .string(let text):
                    await handleWireFrameJSON(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        await handleWireFrameJSON(text)
                    }
                @unknown default:
                    break
                }
            } catch {
                break
            }
        }
        task.cancel(with: .normalClosure, reason: nil)
        self.wsTask = nil
        self.isRealtimeStreaming = false
    }

    private func handleWireFrameJSON(_ raw: String) async {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = obj["payload"] as? [String: Any],
              let frameType = payload["frame"] as? String else { return }

        switch frameType {
        case "shell":
            if let snapObj = payload["snapshot"],
               let snapData = try? JSONSerialization.data(withJSONObject: snapObj),
               let snap = try? JSONDecoder().decode(ShellSnapshot.self, from: snapData) {
                self.shell = snap
                self.isConnected = true
                try? snapData.write(to: cacheURL, options: .atomic)
            }

        case "event_delta":
            guard let ev = payload["event"] as? [String: Any],
                  let evType = ev["type"] as? String else { return }
            switch evType {
            case "project_upserted", "project_deleted", "thread_upserted", "thread_deleted":
                await refreshShell()
                if let tid = selectedThreadId {
                    await loadThread(tid, includeDiff: true)
                }
                if let stid = sideChatThreadId {
                    await loadSideChat(stid)
                }
            case "turn_item_upserted":
                if let tid = selectedThreadId {
                    await loadThread(tid, includeDiff: false)
                }
                if let stid = sideChatThreadId {
                    await loadSideChat(stid)
                }
            default:
                break
            }

        case "terminal_grid_diff":
            guard let termId = payload["terminal_id"] as? String,
                  let cols = payload["cols"] as? Int,
                  let rows = payload["rows"] as? Int,
                  let dirty = payload["dirty_rows"] as? [[String: Any]] else { return }
            let curRow = UInt16(payload["cursor_row"] as? Int ?? 0)
            let curCol = UInt16(payload["cursor_col"] as? Int ?? 0)
            var snap = terminalSnapshots[termId] ?? TerminalSnapshot(
                terminalId: termId,
                cols: UInt16(cols),
                rows: UInt16(rows),
                cursorRow: curRow,
                cursorCol: curCol,
                lines: Array(repeating: "", count: rows)
            )
            if snap.lines.count != rows {
                snap.lines = Array(repeating: "", count: rows)
            }
            for rowObj in dirty {
                if let idx = rowObj["row"] as? Int, let txt = rowObj["text"] as? String, idx < snap.lines.count {
                    snap.lines[idx] = txt
                }
            }
            terminalSnapshots[termId] = TerminalSnapshot(
                terminalId: termId,
                cols: UInt16(cols),
                rows: UInt16(rows),
                cursorRow: curRow,
                cursorCol: curCol,
                lines: snap.lines
            )

        case "terminal_snapshot_data":
            if let snapObj = payload["snapshot"],
               let snapData = try? JSONSerialization.data(withJSONObject: snapObj),
               let snap = try? JSONDecoder().decode(TerminalSnapshot.self, from: snapData) {
                terminalSnapshots[snap.terminalId] = snap
            }

        case "command_output_chunk":
            if let cid = payload["command_id"] as? String,
               let bytes = payload["data"] as? [Int] {
                let rawBytes = bytes.map { UInt8(clamping: $0) }
                if let chunk = String(bytes: rawBytes, encoding: .utf8) {
                    commandOutputs[cid, default: ""] += chunk
                }
            }

        default:
            break
        }
    }

    // ── Core Shell & Thread Operations ──

    public func refreshShell() async {
        do {
            let (data, resp) = try await session.data(from: baseURL.appendingPathComponent("api/shell"))
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                isConnected = false
                return
            }
            let snap = try JSONDecoder().decode(ShellSnapshot.self, from: data)
            self.shell = snap
            self.isConnected = true
            self.lastError = nil
            try? data.write(to: cacheURL, options: .atomic)
            if self.selectedThreadId == nil {
                self.selectedThreadId = snap.activeThreads.first(where: { $0.isSideChat != true })?.id
            }
        } catch {
            isConnected = false
            lastError = error.localizedDescription
        }
    }

    public func refreshSettledThreads() async {
        if let (data, _) = try? await session.data(from: baseURL.appendingPathComponent("api/shell/archived")),
           let list = try? JSONDecoder().decode([ThreadSummary].self, from: data) {
            settledThreads = list
        }
    }

    public func loadThread(_ threadId: String, includeDiff: Bool = true, beforeOrdinal: UInt64? = nil) async {
        selectedThreadId = threadId
        do {
            var comps = URLComponents(url: baseURL.appendingPathComponent("api/threads/\(threadId)"), resolvingAgainstBaseURL: false)
            if let bo = beforeOrdinal {
                comps?.queryItems = [URLQueryItem(name: "before_ordinal", value: "\(bo)"), URLQueryItem(name: "limit", value: "80")]
            }
            guard let url = comps?.url else { return }
            let (data, _) = try await session.data(from: url)
            let page = try JSONDecoder().decode(TimelinePage.self, from: data)
            if beforeOrdinal != nil, let existing = currentPage, existing.thread.id == threadId {
                let merged = page.items + existing.items
                self.currentPage = TimelinePage(
                    thread: page.thread,
                    items: merged,
                    hasEarlier: page.hasEarlier,
                    gapBeforeOrdinal: page.gapBeforeOrdinal,
                    totalItems: page.totalItems
                )
            } else {
                self.currentPage = page
            }
            if includeDiff {
                await refreshDiff(threadId: threadId)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func loadSideChat(_ threadId: String) async {
        sideChatThreadId = threadId
        if let (data, _) = try? await session.data(from: baseURL.appendingPathComponent("api/threads/\(threadId)")),
           let page = try? JSONDecoder().decode(TimelinePage.self, from: data) {
            sideChatPage = page
        }
    }

    public func refreshDiff(threadId: String, baseRef: String = "HEAD") async {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/threads/\(threadId)/diff"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "base", value: baseRef)]
        if let url = comps?.url,
           let (diffData, _) = try? await session.data(from: url),
           let diffs = try? JSONDecoder().decode([DiffFile].self, from: diffData) {
            self.currentDiffs = diffs
        }
        if let (vData, _) = try? await session.data(from: baseURL.appendingPathComponent("api/threads/\(threadId)/viewed")),
           let vList = try? JSONDecoder().decode([String].self, from: vData) {
            self.viewedFiles = Set(vList)
        }
    }

    public func toggleFileViewed(filePath: String) async {
        guard let tid = selectedThreadId else { return }
        let next = !viewedFiles.contains(filePath)
        if next { viewedFiles.insert(filePath) } else { viewedFiles.remove(filePath) }
        _ = await postJSON("api/threads/\(tid)/viewed", body: ["file_path": filePath, "viewed": next])
    }

    public func fetchCommandOutput(commandId: String) async {
        if let (data, _) = try? await session.data(from: baseURL.appendingPathComponent("api/command-output/\(commandId)")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let output = obj["output"] as? String {
            commandOutputs[commandId] = output
        }
    }

    // ── Dispatch Commands ──

    public func createProject(name: String, rootPath: String) async {
        let pid = "prj_\(UUID().uuidString.prefix(8).lowercased())"
        await postDispatch([
            "type": "create_project",
            "project_id": pid,
            "name": name,
            "root_path": rootPath
        ])
        await refreshShell()
        await refreshProjectContext(projectId: pid)
    }

    public func createThread(
        projectId: String,
        title: String,
        provider: String = "claude-default",
        modelId: String? = nil,
        runtimeMode: String = "auto",
        interactionMode: String = "default",
        useWorktree: Bool = false,
        baseBranch: String? = nil,
        isSideChat: Bool = false
    ) async -> String {
        let tid = "thr_\(UUID().uuidString.prefix(8).lowercased())"
        await postDispatch([
            "type": "create_thread",
            "thread_id": tid,
            "project_id": projectId,
            "title": title,
            "provider_instance_id": provider,
            "model_id": modelId as Any,
            "runtime_mode": runtimeMode,
            "interaction_mode": interactionMode,
            "use_worktree": useWorktree,
            "base_branch": baseBranch as Any,
            "parent_thread_id": NSNull(),
            "link_origin": NSNull(),
            "is_side_chat": isSideChat
        ])
        if isSideChat {
            sideChatThreadId = tid
            await loadSideChat(tid)
        } else {
            selectedThreadId = tid
            await refreshShell()
            await loadThread(tid)
        }
        return tid
    }

    public func sendTurn(
        text: String,
        threadId: String? = nil,
        attachments: [AssetRef] = [],
        provider: String? = nil,
        modelId: String? = nil,
        runtimeMode: String? = nil,
        interactionMode: String? = nil
    ) async {
        guard let tid = threadId ?? selectedThreadId,
              (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) else { return }

        let targetThread = (tid == sideChatThreadId) ? sideChatPage?.thread : selectedThread
        // If thread is already working, automatically steer or queue cleanly!
        if targetThread?.runState.isWorking == true {
            await steerRun(threadId: tid, text: text, declinePending: false)
            return
        }

        let rid = "run_\(UUID().uuidString.prefix(8).lowercased())"
        let attDicts: [[String: Any]] = attachments.map {
            ["hash_blake3": $0.hashBlake3, "filename": $0.filename, "mime": $0.mime, "size_bytes": $0.sizeBytes]
        }
        await postDispatch([
            "type": "send_turn",
            "thread_id": tid,
            "run_id": rid,
            "text": text,
            "attachments": attDicts,
            "model_id": modelId as Any,
            "provider_instance_id": provider as Any,
            "runtime_mode": runtimeMode as Any,
            "interaction_mode": interactionMode as Any
        ])
        if tid == sideChatThreadId {
            await loadSideChat(tid)
        } else {
            await loadThread(tid, includeDiff: false)
        }
    }

    public func queueTurn(threadId: String, text: String) async {
        let rid = "run_\(UUID().uuidString.prefix(8).lowercased())"
        await postDispatch([
            "type": "queue_turn",
            "thread_id": threadId,
            "run_id": rid,
            "text": text,
            "attachments": []
        ])
        await refreshShell()
    }

    public func steerRun(threadId: String, text: String, declinePending: Bool) async {
        await postDispatch([
            "type": "steer_run",
            "thread_id": threadId,
            "steer_id": "str_\(UUID().uuidString.prefix(8).lowercased())",
            "text": text,
            "decline_pending_request": declinePending
        ])
        await loadThread(threadId, includeDiff: false)
    }

    public func cancelRun(threadId: String) async {
        await postDispatch([
            "type": "cancel_run",
            "thread_id": threadId,
            "reason": "user_stop"
        ])
        await loadThread(threadId, includeDiff: false)
    }

    public func updateThread(threadId: String, title: String? = nil, pinned: Bool? = nil, runtimeMode: String? = nil, interactionMode: String? = nil) async {
        await postDispatch([
            "type": "update_thread",
            "thread_id": threadId,
            "title": title as Any,
            "provider_instance_id": NSNull(),
            "model_id": NSNull(),
            "runtime_mode": runtimeMode as Any,
            "interaction_mode": interactionMode as Any,
            "pinned": pinned as Any,
            "group_name": NSNull()
        ])
        await refreshShell()
    }

    public func settleThread(_ threadId: String, settled: Bool = true) async {
        await postDispatch([
            "type": "settle_thread",
            "thread_id": threadId,
            "settled": settled
        ])
        if selectedThreadId == threadId && settled {
            selectedThreadId = nil
            currentPage = nil
        }
        await refreshShell()
        await refreshSettledThreads()
    }

    public func deleteThread(_ threadId: String) async {
        await postDispatch(["type": "delete_thread", "thread_id": threadId])
        if selectedThreadId == threadId {
            selectedThreadId = nil
            currentPage = nil
        }
        await refreshShell()
    }

    public func forkThread(_ sourceId: String, upToOrdinal: UInt64? = nil) async {
        let newId = "thr_\(UUID().uuidString.prefix(8).lowercased())"
        await postDispatch([
            "type": "fork_thread",
            "new_thread_id": newId,
            "source_thread_id": sourceId,
            "up_to_ordinal": upToOrdinal as Any,
            "title": NSNull()
        ])
        selectedThreadId = newId
        await refreshShell()
        await loadThread(newId)
    }

    public func compactThread(_ threadId: String) async {
        await postDispatch([
            "type": "trigger_compaction",
            "thread_id": threadId,
            "fork_session_id": "cmp_\(UUID().uuidString.prefix(8).lowercased())"
        ])
        await loadThread(threadId, includeDiff: false)
    }

    public func rollbackCheckpoint(threadId: String, checkpointId: String) async {
        await postDispatch([
            "type": "rollback_checkpoint",
            "thread_id": threadId,
            "checkpoint_id": checkpointId,
            "provider_can_rollback": true
        ])
        await loadThread(threadId, includeDiff: true)
    }

    public func respondApproval(threadId: String? = nil, requestId: String, mode: String, feedback: String? = nil) async {
        guard let tid = threadId ?? selectedThreadId else { return }
        let decision: Any
        switch mode {
        case "session": decision = "approve_session"
        case "once": decision = "approve_once"
        default: decision = ["deny": ["feedback": feedback as Any]]
        }
        await postDispatch([
            "type": "respond_approval",
            "thread_id": tid,
            "request_id": requestId,
            "decision": decision
        ])
        await loadThread(tid, includeDiff: false)
    }

    public func respondUserInput(threadId: String? = nil, requestId: String, answer: String) async {
        guard let tid = threadId ?? selectedThreadId else { return }
        await postDispatch([
            "type": "respond_user_input",
            "thread_id": tid,
            "request_id": requestId,
            "answer": answer
        ])
        await loadThread(tid, includeDiff: false)
    }

    public func respondSecret(threadId: String? = nil, requestId: String, secretValue: String, saveToKeychain: Bool) async {
        guard let tid = threadId ?? selectedThreadId else { return }
        if saveToKeychain {
            KeychainVault.save(key: "secret_\(requestId)", value: secretValue)
        }
        await postDispatch([
            "type": "respond_secret",
            "thread_id": tid,
            "request_id": requestId,
            "delivered_via": saveToKeychain ? "keychain" : "ephemeral_memory"
        ])
        await loadThread(tid, includeDiff: false)
    }

    public func approvePlan(threadId: String? = nil, itemId: String, approved: Bool, feedback: String? = nil) async {
        guard let tid = threadId ?? selectedThreadId else { return }
        await postDispatch([
            "type": "approve_plan",
            "thread_id": tid,
            "item_id": itemId,
            "approved": approved,
            "feedback": feedback as Any
        ])
        await loadThread(tid, includeDiff: false)
    }

    // ── Project Files, Git, PRs & Issues ──

    public func refreshProjectContext(projectId: String) async {
        async let f: () = loadFiles(projectId: projectId, path: currentDirPath)
        async let g: () = refreshGit(projectId: projectId)
        _ = await (f, g)
    }

    public func loadFiles(projectId: String, path: String = "") async {
        currentDirPath = path
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/projects/\(projectId)/files"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "path", value: path)]
        if let url = comps?.url,
           let (data, _) = try? await session.data(from: url),
           let list = try? JSONDecoder().decode([FileEntry].self, from: data) {
            fileEntries = list
        }
    }

    public func readFile(projectId: String, path: String) async {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/projects/\(projectId)/file"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "path", value: path)]
        if let url = comps?.url,
           let (data, _) = try? await session.data(from: url),
           let content = try? JSONDecoder().decode(FileContent.self, from: data) {
            selectedFileContent = content
        }
    }

    public func saveFile(projectId: String, path: String, content: String) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/projects/\(projectId)/file"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path, "content": content])
        _ = try? await session.data(for: req)
        if let tid = selectedThreadId {
            await refreshDiff(threadId: tid)
        }
    }

    public func searchProjectContents(projectId: String, query: String) async {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            fileSearchHits = []
            return
        }
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/projects/\(projectId)/search"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "q", value: query)]
        if let url = comps?.url,
           let (data, _) = try? await session.data(from: url),
           let hits = try? JSONDecoder().decode([ContentSearchMatch].self, from: data) {
            fileSearchHits = hits
        }
    }

    public func openInEditor(projectId: String) async {
        _ = await postJSON("api/projects/\(projectId)/open-editor", body: [:])
    }

    public func refreshGit(projectId: String) async {
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/projects/\(projectId)/git/status")),
           let st = try? JSONDecoder().decode(GitStatusInfo.self, from: d) {
            gitStatus = st
        }
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/projects/\(projectId)/git/refs")),
           let refs = try? JSONDecoder().decode([GitBranchRef].self, from: d) {
            gitRefs = refs
        }
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/projects/\(projectId)/git/commits")),
           let commits = try? JSONDecoder().decode([GitCommitInfo].self, from: d) {
            gitCommits = commits
        }
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/projects/\(projectId)/git/worktrees")),
           let wts = try? JSONDecoder().decode([WorktreeInfo].self, from: d) {
            worktrees = wts
        }
    }

    public func switchBranch(projectId: String, name: String) async {
        _ = await postJSON("api/projects/\(projectId)/git/switch", body: ["name": name])
        await refreshGit(projectId: projectId)
    }

    public func createBranch(projectId: String, name: String) async {
        _ = await postJSON("api/projects/\(projectId)/git/branch", body: ["name": name])
        await refreshGit(projectId: projectId)
    }

    public func gitPull(projectId: String) async {
        _ = await postJSON("api/projects/\(projectId)/git/pull", body: [:])
        await refreshGit(projectId: projectId)
    }

    public func gitCommit(projectId: String, message: String) async {
        _ = await postJSON("api/projects/\(projectId)/git/commit", body: ["message": message])
        await refreshGit(projectId: projectId)
        if let tid = selectedThreadId { await refreshDiff(threadId: tid) }
    }

    public func gitPush(projectId: String) async {
        let (status, data) = await postJSONWithStatus("api/projects/\(projectId)/git/push", body: [:])
        if status == 428,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let digest = obj["digest"] as? String,
           let hooks = obj["hooks"] as? [String] {
            pendingHookApproval = (projectId, digest, hooks)
        } else {
            await refreshGit(projectId: projectId)
        }
    }

    public func approvePushHooksAndRetry() async {
        guard let pending = pendingHookApproval else { return }
        pendingHookApproval = nil
        _ = await postJSON("api/projects/\(pending.projectId)/git/approve-hooks", body: ["digest": pending.digest])
        await gitPush(projectId: pending.projectId)
    }

    public func refreshPullRequestsAndIssues(projectId: String) async {
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/projects/\(projectId)/prs")),
           let prs = try? JSONDecoder().decode([PullRequestSummary].self, from: d) {
            pullRequests = prs
        }
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/projects/\(projectId)/issues")),
           let iss = try? JSONDecoder().decode([IssueSummary].self, from: d) {
            issues = iss
        }
    }

    public func loadPullRequestDetail(projectId: String, number: UInt64) async {
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/projects/\(projectId)/prs/\(number)")),
           let detail = try? JSONDecoder().decode(PullRequestDetail.self, from: d) {
            selectedPrDetail = detail
        }
    }

    public func mergePullRequest(projectId: String, number: UInt64, method: String = "squash") async {
        _ = await postJSON("api/projects/\(projectId)/prs/\(number)/merge", body: ["method": method])
        await refreshPullRequestsAndIssues(projectId: projectId)
    }

    public func reviewPullRequest(projectId: String, number: UInt64, event: String, body: String) async {
        _ = await postJSON("api/projects/\(projectId)/prs/\(number)/review", body: ["event": event, "body": body])
        await loadPullRequestDetail(projectId: projectId, number: number)
    }

    // ── PTY Terminals ──

    public func openTerminal(terminalId: String, cwd: String, cols: UInt16 = 92, rows: UInt16 = 26) async {
        let (_, data) = await postJSONWithStatus("api/terminals", body: [
            "terminal_id": terminalId,
            "cwd": cwd,
            "cols": Int(cols),
            "rows": Int(rows)
        ])
        if let snap = try? JSONDecoder().decode(TerminalSnapshot.self, from: data) {
            terminalSnapshots[terminalId] = snap
        }
    }

    public func writeTerminal(terminalId: String, input: String) async {
        _ = await postJSON("api/terminals/\(terminalId)/write", body: ["input": input])
    }

    public func clearTerminal(terminalId: String) async {
        _ = await postJSON("api/terminals/\(terminalId)/clear", body: [:])
    }

    // ── Providers, Settings, MCP, Schedules, Peers, Devices, Preview, Assets, Diagnostics ──

    public func refreshProviders() async {
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/providers")),
           let list = try? JSONDecoder().decode([ProviderInstanceStatus].self, from: d) {
            providers = list
        }
    }

    public func refreshSettings() async {
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/settings")),
           let s = try? JSONDecoder().decode(ServerSettings.self, from: d) {
            settings = s
        }
    }

    public func saveSettings(_ updated: ServerSettings) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/settings"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(updated)
        if let (d, _) = try? await session.data(for: req),
           let saved = try? JSONDecoder().decode(ServerSettings.self, from: d) {
            settings = saved
        }
    }

    public func refreshAdminData() async {
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/mcp-servers")),
           let list = try? JSONDecoder().decode([McpServerConfig].self, from: d) {
            mcpServers = list
        }
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/schedules")),
           let list = try? JSONDecoder().decode([ScheduledTask].self, from: d) {
            schedules = list
        }
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/peers")),
           let list = try? JSONDecoder().decode([PeerLink].self, from: d) {
            peers = list
        }
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/diagnostics")),
           let diag = try? JSONDecoder().decode(DiagnosticsReport.self, from: d) {
            diagnostics = diag
        }
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/pair")),
           let pair = try? JSONDecoder().decode(PairingResponse.self, from: d) {
            pairingInfo = pair
        }
    }

    public func addMcpServer(_ cfg: McpServerConfig) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/mcp-servers"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(cfg)
        _ = try? await session.data(for: req)
        await refreshAdminData()
    }

    public func addScheduledTask(projectId: String, title: String, prompt: String, intervalSecs: UInt64) async {
        let task = ScheduledTask(
            id: "sch_\(UUID().uuidString.prefix(8).lowercased())",
            projectId: projectId,
            title: title,
            prompt: prompt,
            providerInstanceId: settings?.defaultProviderInstanceId ?? "claude-default",
            runtimeMode: "auto",
            intervalSecs: intervalSecs,
            cronExpr: nil,
            enabled: true,
            webhookToken: "whk_\(UUID().uuidString.prefix(12).lowercased())",
            lastRunAtMs: nil,
            lastThreadId: nil,
            runCount: 0
        )
        var req = URLRequest(url: baseURL.appendingPathComponent("api/schedules"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(task)
        _ = try? await session.data(for: req)
        await refreshAdminData()
    }

    public func runScheduleNow(_ id: String) async {
        _ = await postJSON("api/schedules/\(id)/run", body: [:])
        await refreshShell()
        await refreshAdminData()
    }

    public func reclaimDatabaseSpace() async {
        _ = await postJSON("api/diagnostics/reclaim", body: [:])
        await refreshAdminData()
    }

    public func refreshDevices() async {
        if let (d, _) = try? await session.data(from: baseURL.appendingPathComponent("api/devices")),
           let list = try? JSONDecoder().decode([DeviceInfo].self, from: d) {
            devices = list
        }
    }

    public func bootDevice(_ id: String) async {
        _ = await postJSON("api/devices/\(id)/boot", body: [:])
        await refreshDevices()
    }

    public func fetchDeviceScreenshot(_ id: String) async -> Data? {
        if let (d, resp) = try? await session.data(from: baseURL.appendingPathComponent("api/devices/\(id)/screenshot")),
           let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
            return d
        }
        return nil
    }

    public func uploadAttachment(filename: String, mime: String, data: Data) async -> AssetRef? {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/assets"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "filename", value: filename),
            URLQueryItem(name: "mime", value: mime)
        ]
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = data
        if let (respData, _) = try? await session.data(for: req),
           let ref = try? JSONDecoder().decode(AssetRef.self, from: respData) {
            return ref
        }
        return nil
    }

    public func search(_ query: String) async {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            searchResults = []
            return
        }
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/search"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = comps?.url else { return }
        if let (data, _) = try? await session.data(from: url),
           let hits = try? JSONDecoder().decode([SearchHit].self, from: data) {
            searchResults = hits
        }
    }

    /// Parses a `fondation://pair?env=...&endpoint=...&pk=...#secret=...` URI and connects immediately.
    public func applyPairingURI(_ uri: String) -> Bool {
        guard uri.hasPrefix("fondation://pair?"),
              let rest = uri.split(separator: "?", maxSplits: 1).last else { return false }
        let parts = rest.split(separator: "#", maxSplits: 1)
        let query = String(parts[0])
        var endpoint: String?
        var envId: String?
        for item in query.split(separator: "&") {
            let kv = item.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                if kv[0] == "endpoint" { endpoint = String(kv[1]) }
                if kv[0] == "env" { envId = String(kv[1]) }
            }
        }
        if parts.count == 2, let eid = envId {
            let sec = String(parts[1]).replacingOccurrences(of: "secret=", with: "")
            KeychainVault.save(key: "pair_\(eid)", value: sec)
        }
        guard let ep = endpoint, let url = URL(string: ep) else { return false }
        reconnect(to: url)
        return true
    }

    // ── Low-Level HTTP Helpers ──

    private func postDispatch(_ command: [String: Any]) async {
        let envelope: [String: Any] = [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": command
        ]
        _ = await postJSON("api/dispatch", body: envelope)
    }

    private func postJSON(_ path: String, body: [String: Any]) async -> Data {
        await postJSONWithStatus(path, body: body).1
    }

    private func postJSONWithStatus(_ path: String, body: [String: Any]) async -> (Int, Data) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        if let (data, resp) = try? await session.data(for: req),
           let http = resp as? HTTPURLResponse {
            return (http.statusCode, data)
        }
        return (0, Data())
    }
}
