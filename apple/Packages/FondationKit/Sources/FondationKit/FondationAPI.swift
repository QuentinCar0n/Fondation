import Foundation
import Observation

@Observable
@MainActor
public final class FondationStoreViewModel {
    public var baseURL: URL
    public var shell: ShellSnapshot?
    public var selectedThreadId: String?
    public var currentPage: TimelinePage?
    public var currentDiffs: [DiffFile] = []
    public var searchResults: [SearchHit] = []
    public var isConnected: Bool = false
    public var lastError: String?

    private let session: URLSession
    private let cacheURL: URL
    private var pollTask: Task<Void, Never>?

    public init(baseURL: URL = URL(string: "http://127.0.0.1:7433")!) {
        self.baseURL = baseURL
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        self.session = URLSession(configuration: cfg)
        let appSup = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheURL = appSup.appendingPathComponent("fondation-shell-cache.json")
        // Instant first-frame hydration from local cache (zero blank screen on Mac & iOS).
        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? JSONDecoder().decode(ShellSnapshot.self, from: data) {
            self.shell = cached
            self.selectedThreadId = cached.activeThreads.first?.id
        }
    }

    public func startSync() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshShell()
                if let tid = self.selectedThreadId {
                    await self.loadThread(tid)
                }
                try? await Task.sleep(for: .milliseconds(750))
            }
        }
    }

    public func stopSync() {
        pollTask?.cancel()
        pollTask = nil
    }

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
                self.selectedThreadId = snap.activeThreads.first?.id
            }
        } catch {
            isConnected = false
            lastError = error.localizedDescription
        }
    }

    public func loadThread(_ threadId: String) async {
        selectedThreadId = threadId
        do {
            let (data, _) = try await session.data(from: baseURL.appendingPathComponent("api/threads/\(threadId)"))
            self.currentPage = try JSONDecoder().decode(TimelinePage.self, from: data)
            let (diffData, _) = try await session.data(from: baseURL.appendingPathComponent("api/threads/\(threadId)/diff"))
            self.currentDiffs = (try? JSONDecoder().decode([DiffFile].self, from: diffData)) ?? []
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func createProject(name: String, rootPath: String) async {
        let pid = "prj_\(UUID().uuidString.prefix(8).lowercased())"
        let body: [String: Any] = [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": [
                "type": "create_project",
                "project_id": pid,
                "name": name,
                "root_path": rootPath
            ]
        ]
        await postDispatch(body)
        await refreshShell()
    }

    public func createThread(projectId: String, title: String, provider: String = "claude-default", runtimeMode: String = "auto") async {
        let tid = "thr_\(UUID().uuidString.prefix(8).lowercased())"
        let body: [String: Any] = [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": [
                "type": "create_thread",
                "thread_id": tid,
                "project_id": projectId,
                "title": title,
                "provider_instance_id": provider,
                "model_id": NSNull(),
                "runtime_mode": runtimeMode,
                "interaction_mode": "default",
                "use_worktree": false,
                "base_branch": NSNull()
            ]
        ]
        await postDispatch(body)
        selectedThreadId = tid
        await refreshShell()
        await loadThread(tid)
    }

    public func sendTurn(text: String, provider: String? = nil, runtimeMode: String? = nil, interactionMode: String? = nil) async {
        guard let tid = selectedThreadId, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let rid = "run_\(UUID().uuidString.prefix(8).lowercased())"
        let body: [String: Any] = [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": [
                "type": "send_turn",
                "thread_id": tid,
                "run_id": rid,
                "text": text,
                "attachments": [],
                "model_id": NSNull(),
                "provider_instance_id": provider as Any,
                "runtime_mode": runtimeMode as Any,
                "interaction_mode": interactionMode as Any
            ]
        ]
        await postDispatch(body)
        await loadThread(tid)
    }

    public func respondApproval(requestId: String, approve: Bool) async {
        guard let tid = selectedThreadId else { return }
        let decision: Any = approve ? "approve_once" : ["deny": ["feedback": NSNull()]]
        let body: [String: Any] = [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": [
                "type": "respond_approval",
                "thread_id": tid,
                "request_id": requestId,
                "decision": decision
            ]
        ]
        await postDispatch(body)
        await loadThread(tid)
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

    private func postDispatch(_ json: [String: Any]) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: json)
        _ = try? await session.data(for: req)
    }
}
