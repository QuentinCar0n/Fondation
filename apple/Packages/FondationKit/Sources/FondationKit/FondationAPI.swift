import Foundation
import Network
import Observation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Complete real-time client store for Fondation Ultra (macOS, iOS, iPadOS).
/// Hydrates on frame 0 from local disk cache, then maintains a persistent `/ws-json` push stream
/// receiving instant `EventDelta`, `TerminalGridDiff`, and `CommandOutputChunk` frames.
@Observable
@MainActor
public final class FondationStoreViewModel {
    public var baseURL: URL
    /// [threads-B] Reason of the last refused create_thread, nil after a success.
    public var createThreadFailure: String?
    /// [threads-A] Reason of the last send_turn the daemon refused (managed policy maxRuntimeMode), nil after a success.
    public var sendTurnFailure: String?
    /// The last thread action the daemon refused or never got (stop, delete, answer, approval...), nil once
    /// shown and dismissed. The app shows it with Try again when `canRetry`.
    public var actionFailure: ActionFailure?
    @ObservationIgnored var actionFailureEnvelope: [String: Any]?
    /// A message this app sent (turn or steer), per send: the Mac timeline sticks to its end again then,
    /// even when the reader had scrolled up.
    public struct LocalSend: Equatable, Sendable {
        public let threadId: String
        public let count: Int
    }
    public private(set) var lastLocalSend: LocalSend?
    public var shell: ShellSnapshot? {
        // Icônes de projet : le magasin partagé suit le démon et la liste des projets.
        didSet { if let shell, shell.projects != oldValue?.projects { ProjectIconStore.shared.sync(base: baseURL, projects: shell.projects) } }
    }
    public var settledThreads: [ThreadSummary] = []
    /// Fils archivés (`archived_at_ms`, GET /api/threads/archived) : hors des listes, badge « Archived » en recherche.
    public var archivedThreadIds: Set<String> = []
    /// Liste complète des fils archivés, plus récents d'abord (page Archived, chargée à la demande).
    public var archivedThreads: [ThreadSummary] = []
    public var selectedThreadId: String?
    /// Vrai quand l'utilisateur a ouvert un brouillon : aucune auto-sélection ne doit l'écraser.
    public var draftRequested = false
    private var didAutoSelect = false
    /// Thread choisi d'après le cache disque (peut venir d'un autre démon) : oublié s'il n'existe pas ici.
    private var cacheSelectedId: String?
    public var currentPage: TimelinePage? {
        didSet { currentPageDidChange(from: oldValue) }
    }
    /// `currentPage` came from the on-device thread cache, not yet from the daemon.
    public internal(set) var currentPageIsCached = false
    @ObservationIgnored var settingCachedPage = false
    @ObservationIgnored var recentPages = RecentThreadPages()
    @ObservationIgnored var creating: [String: CreatingThread] = [:] // FondationAPI+CreatingThreads.swift
    @ObservationIgnored var pageCacheWrite: Task<Void, Never>?
    public var sideChatThreadId: String?
    public var sideChatPage: TimelinePage?
    /// Bots of this daemon (`GET /api/bots`, live `bot.*` events; FondationAPI+Bots.swift).
    public var bots: [Bot] = []
    /// Global bot stop (`bots.stopped`).
    public var botsStopped = false
    /// Bot driving the screen now (`bots.screen`), nil when none.
    public var botScreenHolder: String?
    /// Latest journal entry per bot id (live `bot.journal`).
    public var botLatestJournal: [String: BotJournalEntry] = [:]
    @ObservationIgnored var botsRefreshTask: Task<Void, Never>?
    /// Bumped by each bot list request and by an environment switch: only the latest answer applies.
    @ObservationIgnored var botsGeneration = 0
    /// Active threads paged past the shell's cap (FondationAPI+ActiveThreads.swift).
    @ObservationIgnored var activePaging = ActivePagingState()
    public var currentDiffs: [DiffFile] = []
    /// « Loading diff… » pendant la lecture, « Retry loading diff » si elle échoue.
    public var diffLoading = false
    public var diffLoadFailed = false
    public var viewedFiles: Set<String> = []
    public var searchResults: [SearchHit] = []
    /// Trous de la timeline chargée (id de l'item qui suit le trou), voir FondationAPI+TimelineGaps.
    public var timelineGapItemIds: Set<String> = []
    public var loadingSkippedTurns = false
    public var providers: [ProviderInstanceStatus] = []
    /// Claude and Codex accounts (`GET /api/accounts`, FondationAPI+ProviderAccounts.swift).
    public var providerAccounts: [ProviderAccount] = [] {
        didSet { ProviderAccountBook.shared.accounts = providerAccounts }
    }
    public var settings: ServerSettings?
    public var mcpServers: [McpServerConfig] = []
    /// État OAuth de chaque serveur MCP, tenu par le daemon (`/api/mcp-oauth/servers`).
    public var mcpSignIns: [String: McpSignInState] = [:]
    public var schedules: [ScheduledTask] = []
    public var peers: [PeerLink] = []
    public var diagnostics: DiagnosticsReport?
    public var devices: [DeviceInfo] = []
    /// Appareil affiché en mini-fenêtre flottante dans le chat (vue "Open").
    public var floatingDeviceId: String?
    /// Appareil ouvert dans le panneau Device (vue écran + rail de contrôles).
    public var openDeviceId: String?
    /// Avertissement de découverte ("Device discovery on This machine reported a warning.").
    public var deviceDiscoveryWarning: String?
    /// Discovery could not reach the daemon at all (the panel shows an error, not "No simulators").
    public var deviceDiscoveryFailed = false
    /// The first discovery answered or failed: before it, the Device panel shows a loading state.
    public var deviceDiscoveryDone = false
    /// Device hosts of Settings > Devices (SSH, Simlock, Expo), as the daemon last listed them.
    public var deviceHosts: [DeviceHostEntry] = []
    public var deviceDetails: [String: DeviceDetail] = [:]
    public var deviceEvents: [String: [DeviceEvent]] = [:]
    public var previewTabs: [PreviewTabInfo] = []
    public var pairingInfo: PairingResponse?

    // Project / Workspace live inspector state
    public var currentDirPath: String = ""
    public var fileEntries: [FileEntry] = []
    public var selectedFileContent: FileContent?
    public var fileSearchHits: [ContentSearchMatch] = []
    public var gitStatus: GitStatusInfo?
    public var gitRefs: [GitBranchRef] = []
    /// Projet auquel `gitStatus` et `gitRefs` se rapportent (nil tant que rien n'est chargé).
    public var gitStatusProjectId: String?
    public var gitRefsProjectId: String?
    public var gitCommits: [GitCommitInfo] = []
    public var worktrees: [WorktreeInfo] = []
    public var pullRequests: [PullRequestSummary] = []
    public var selectedPrDetail: PullRequestDetail?
    public var issues: [IssueSummary] = []
    public var pendingHookApproval: (projectId: String, digest: String, hooks: [String])?

    // Live PTY & Command Output streaming state
    public var terminalSnapshots: [String: TerminalSnapshot] = [:]
    /// Tail of each recent command's output (see `CommandOutputBuffer`): written at most about
    /// 10 times a second, whatever the number of chunks the daemon pushes.
    public var commandOutputs: [String: String] = [:]
    /// Output chunks received since the last write to `commandOutputs`.
    @ObservationIgnored private var commandOutputBuffer = CommandOutputBuffer()
    @ObservationIgnored private var commandOutputFlush: Task<Void, Never>?
    /// Streaming deltas waiting for their batch (PERF3, WireFrameInbox.swift).
    @ObservationIgnored let frameCoalescer = WireFrameCoalescer()
    /// Thread-command-output : message d'échec du chargement de la sortie, par commande.
    public var commandOutputErrors: [String: String] = [:]

    // Connection state
    public var isConnected: Bool = false
    /// [threads-B1] HTTP status of the last send_turn dispatch (0: the host did not answer).
    public private(set) var lastSendTurnStatus: Int = 0
    /// HTTP status of the last create_thread dispatch (0: the host did not answer).
    public private(set) var lastCreateThreadStatus: Int = 0
    public var isRealtimeStreaming: Bool = false
    public var lastError: String?
    /// Scopes `api/connection/scopes` gave, with the base URL they belong to (`grantedScopes`).
    var fetchedScopes: (base: String, scopes: Set<String>)?
    /// A pairing link that failed, or "this device was removed" after a 401 to its token.
    public internal(set) var pairingNotice: String?
    /// The code the Mac shows while it asks to approve this device ("Require approval for new devices").
    public internal(set) var pairingApprovalCode: String?
    /// Vrai tant que `shell` vient du cache disque (pas encore confirmé par le démon) ou que le
    /// démon ne répond plus : l'interface doit alors montrer l'état (bandeau, Retry now,
    /// Environment unavailable) et non cet état comme s'il était joignable.
    public var shellIsStale: Bool = false
    /// URL du démon dont vient `shell` (le cache est lié à l'environnement actif).
    public private(set) var shellSourceURL: URL?
    /// Au moins une tentative de connexion a abouti ou échoué depuis le lancement ou le dernier changement d'environnement.
    public var hasAttemptedConnection = false
    /// Tentatives échouées consécutives.
    public var failedAttempts = 0

    /// Time from the last lost event stream to a confirmed reconnect, in ms (diagnostics).
    public private(set) var lastReconnectMs: Int?
    /// Event stream keepalive: a ping every `streamPingEvery` s that gets no pong within
    /// `streamPingTimeout` s ends the stream, so a half-open socket (Mac asleep, Wi-Fi gone)
    /// never leaves a "connected" UI that receives nothing.
    /// 5 s + 4 s: a dead stream is noticed within 9 s in the foreground (it was up to 28 s).
    /// A ping costs a few bytes; a suspended app runs no timer, so the background pays nothing.
    nonisolated static let streamPingEvery: TimeInterval = 5
    nonisolated static let streamPingTimeout: TimeInterval = 4

    /// Rebuilt by `applyLocalAuth` when the local daemon's token header changes (I11).
    @ObservationIgnored public internal(set) var session: URLSession
    /// The local daemon's API token, for the bot actions that need it on loopback (I11).
    @ObservationIgnored let localAuth: LocalDaemonAuth
    private var cacheURL: URL
    private var wsTask: URLSessionWebSocketTask?
    /// Bytes received on the event socket (perf probe).
    @ObservationIgnored public internal(set) var wsBytesReceived = 0
    /// Appends applied per streaming reply since its last whole snapshot (`stream_append` frames).
    @ObservationIgnored var streamVersions: [String: UInt64] = [:]
    /// Last `stream_resync` asked per item: at most one a second.
    @ObservationIgnored var streamResyncAt: [String: Date] = [:]
    private var syncLoopTask: Task<Void, Never>?
    /// First retry after a lost stream is immediate: over Fondation Connect the tunnel holds the
    /// request until its link is back, so there is nothing to wait for.
    @ObservationIgnored private var syncBackoff = ReconnectBackoff(base: 0.4, cap: 2, firstRetry: 0.02, hostOfflineCap: 2)
    /// Pending "mark the shell stale" after the stream dropped (see `streamDropped`).
    @ObservationIgnored private var staleGrace: Task<Void, Never>?
    /// Latency probe: when the app launched or came back, and which milestones are still due.
    @ObservationIgnored private var latencyMark: (at: Date, reason: String, shell: Bool, stream: Bool)?
    /// Diagnostics sink (the iOS app writes it to the tunnel log). Never receives payloads.
    nonisolated(unsafe) public static var diagnostic: (@Sendable (String) -> Void)?
    /// A stream that drops is given this long to come back before the UI says "Reconnecting".
    nonisolated static let staleGraceSeconds: TimeInterval = 1.5
    @ObservationIgnored private var backoffSleep: Task<Void, Never>?
    @ObservationIgnored private var attemptStartedAt: Date?
    /// When the live event stream was lost, nil while it is up (or before it ever was). The
    /// "Reconnecting" pill counts its grace from here, not from when the UI noticed.
    @ObservationIgnored public private(set) var streamLostAt: Date?
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPathSatisfied: Bool?
    @ObservationIgnored private var lastPathInterfaces: String?
    /// Refreshes asked by the event stream, run one at a time outside the receive loop (see `requestRefresh`).
    @ObservationIgnored private var pendingRefresh = PendingRefresh()
    @ObservationIgnored private var refreshRunner: Task<Void, Never>?
    /// Earlier windows on their way, as "thread:before_ordinal": a second request for one is dropped.
    @ObservationIgnored var earlierLoads: Set<String> = []
    /// The open thread's first page could not be loaded (after a few retries): the thread screen
    /// shows an error with Retry instead of an endless skeleton. See `FondationAPI+ThreadLoad.swift`.
    public internal(set) var threadLoadFailure: ThreadLoadFailure?
    @ObservationIgnored var threadLoadRetry: Task<Void, Never>?
    @ObservationIgnored var threadLoadBackoff = ReconnectBackoff(base: 1, cap: 8, firstRetry: 0.5, hostOfflineCap: 4)
    @ObservationIgnored var threadLoadBackoffThread: String?
    /// The Settled list was loaded once: from then on the event stream keeps it current.
    @ObservationIgnored private var settledLoaded = false

    struct PendingRefresh: Equatable {
        var shell = false
        var settled = false
        var thread = false
        var diff = false
        var isEmpty: Bool { !shell && !settled && !thread }
    }

    /// `FONDATION_DAEMON_URL` (env) points the app at another daemon, e.g. a perf daemon
    /// seeded with a long thread, without touching the demo daemon on :7433.
    public static var defaultBaseURL: URL {
        (ProcessInfo.processInfo.environment["FONDATION_DAEMON_URL"] ?? UserDefaults.standard.string(forKey: "FONDATION_DAEMON_URL"))
            .flatMap(URL.init(string:)) ?? URL(string: "http://127.0.0.1:7433")!
    }

    public init(baseURL: URL = FondationStoreViewModel.defaultBaseURL, localAuth: LocalDaemonAuth = .shared) {
        self.baseURL = baseURL
        self.localAuth = localAuth
        self.session = Self.makeSession(for: baseURL, auth: localAuth)
        self.cacheURL = Self.shellCacheURL(for: baseURL)
        // Ancien cache global (v2) : il ne dit pas de quel démon il vient, on l'oublie.
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: caches.appendingPathComponent("fondation-shell-cache-v2.json"))
        }
        loadCachedShell()
    }

    /// Un fichier de cache par démon : l'état d'un autre environnement n'est jamais affiché ici.
    nonisolated static func shellCacheURL(for base: URL) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let key = DaemonIdentity.key(base).map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return caches.appendingPathComponent("fondation-shell-cache-v3-\(String(key)).json")
    }

    private struct CachedShell: Codable { let baseURL: String; let snapshot: ShellSnapshot }

    private func loadCachedShell() {
        loadCachedProviders()
        shell = nil
        shellSourceURL = nil
        shellIsStale = false
        guard let data = try? Data(contentsOf: cacheURL),
              let cached = try? JSONDecoder().decode(CachedShell.self, from: data),
              DaemonIdentity.same(cached.baseURL, baseURL) else { return }
        shell = cached.snapshot
        shellSourceURL = baseURL
        shellIsStale = true
        // `draftRequested` (iOS: navigation by pushed routes, or an open draft): an environment
        // switch must not replace the chat on screen with the cache's latest thread.
        guard !draftRequested else { return }
        selectedThreadId = cached.snapshot.activeThreads.first(where: { $0.isSideChat != true })?.id
        cacheSelectedId = selectedThreadId
    }

    private func writeShellCache(_ snap: ShellSnapshot) {
        // PERF3: encoded and written off the main thread, at most one write per `ShellCacheWriter.delay`.
        let entry = CachedShell(baseURL: baseURL.absoluteString, snapshot: snap), url = cacheURL
        Task { await ShellCacheWriter.shared.schedule(url) { try? JSONEncoder().encode(entry) } }
    }

    /// Le démon actif ne répond plus : l'état affiché devient périmé.
    private func markUnreachable(_ message: String) {
        isConnected = false
        isRealtimeStreaming = false
        shellIsStale = shell != nil
        lastError = message
        hasAttemptedConnection = true
        failedAttempts += 1
        // Over Fondation Connect the daemon is behind this device's loopback tunnel: a request
        // that cannot reach it while the tunnel is online means iOS reclaimed the tunnel's
        // listening socket. The tunnel binds it again (spaced out), so the app heals by itself.
        if baseURL.host() == "127.0.0.1", let port = baseURL.port {
            AccountStore.shared.repairTunnel(port: port, reconnect: false)
        }
        // Diagnostics: a failed attempt after launch or a return to the foreground is written to
        // the tunnel log too (1st, 2nd, 4th, 8th... failure), so a stuck "Connecting" can be told
        // apart from a dead tunnel. The message is the request error, never content.
        if let m = latencyMark, !m.shell, failedAttempts & (failedAttempts - 1) == 0 {
            let ms = Int(Date().timeIntervalSince(m.at) * 1000)
            Self.diagnostic?("[store] attempt \(failedAttempts) failed \(ms) ms after \(m.reason): \(message)")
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
        applyLocalAuth() // new base URL, or the local daemon's token now readable
        // A second call (a reopened Mac window) replaces the running loop: its socket closes too,
        // so two sockets never stay open, and the old loop leaves the new `wsTask` alone.
        syncLoopTask?.cancel()
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        frameCoalescer.discard()
        startLifecycleObservers()
        markLatency("start")
        syncLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.attemptStartedAt = Date()
                // Only the shell gates the live stream. Providers can take seconds on a daemon
                // that just started (it probes every CLI): waiting for them kept a reconnected
                // app without live events for up to the 15 s request timeout.
                await self.refreshShell()
                self.attemptStartedAt = nil
                if self.isConnected {
                    Task { [weak self] in await self?.refreshSecondary() }
                    if let lost = self.streamLostAt {
                        self.lastReconnectMs = Int(Date().timeIntervalSince(lost) * 1000)
                        self.streamLostAt = nil
                    }
                    let streamStartedAt = Date()
                    await self.runWebSocketLoop()
                    // Reset the backoff only after a stream that stayed up: a socket that drops
                    // right after opening while HTTP answers otherwise looped every ~25 ms, each
                    // time refetching the shell and rewriting the disk cache.
                    if Date().timeIntervalSince(streamStartedAt) >= RelayLinkPolicy.stableLinkSeconds {
                        self.syncBackoff.reset()
                    }
                    if !Task.isCancelled && self.streamLostAt == nil { self.streamLostAt = Date() }
                }
                // A cancelled loop was replaced (startSync, stopSync): the state is no longer its own.
                if Task.isCancelled { return }
                self.isRealtimeStreaming = false
                // A live stream that just dropped is most often a daemon restart: retry every
                // 0.5 s for a while so the app is back right after the daemon (ReconnectBackoff).
                let sinceLost = self.streamLostAt.map { Date().timeIntervalSince($0) }
                await self.sleepUnlessKicked(ReconnectBackoff.restartAware(self.syncBackoff.next(), sinceLost: sinceLost))
            }
        }
    }

    /// Waits out the backoff; `kickSync` ends the wait early.
    private func sleepUnlessKicked(_ seconds: TimeInterval) async {
        let t = Task<Void, Never> { _ = try? await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }
        backoffSleep = t
        await t.value
        backoffSleep = nil
    }

    /// Something suggests the daemon is reachable again (app active, network back, tunnel
    /// online, Mac awake): retry now instead of waiting out the backoff, and make sure a
    /// stream that looks alive really is.
    public func kickSync(reason: String) {
        guard syncLoopTask != nil else { return }
        syncBackoff.reset()
        let r = reason.lowercased()
        if r.contains("becomeactive") || r.contains("didwake") || r.contains("scene active") { markLatency("active") }
        if let sleeping = backoffSleep {
            sleeping.cancel()
        } else if let task = wsTask, isRealtimeStreaming {
            // A suspended app (phone in the background, relay reconnecting) may have missed
            // events: read the lists again now, without waiting for the ping below.
            requestRefresh { $0.shell = true; $0.settled = true; $0.thread = true }
            Task { [weak self] in
                if await Self.ping(task, timeout: Self.streamPingTimeout / 2) {
                    self?.noteLatency(stream: true)
                    return
                }
                guard let self, self.wsTask === task else { return }
                Self.diagnostic?("[store] stream did not answer a ping after \(reason): reopening")
                task.cancel(with: .abnormalClosure, reason: nil)
            }
        } else if let started = attemptStartedAt, Date().timeIntervalSince(started) > 2 {
            // An attempt began on the previous network and may wait for its 15 s timeout.
            stopSync()
            startSync()
        }
    }

    /// Starts a latency measurement (launch, back to the foreground). The first one wins until
    /// both milestones are reached.
    private func markLatency(_ reason: String) {
        if let m = latencyMark, Date().timeIntervalSince(m.at) < 5 { return }
        latencyMark = (Date(), reason, false, false)
    }

    /// A milestone of the current measurement: fresh shell from the daemon, or live stream.
    private func noteLatency(shell: Bool = false, stream: Bool = false) {
        guard var m = latencyMark else { return }
        let ms = Int(Date().timeIntervalSince(m.at) * 1000)
        if shell && !m.shell { m.shell = true; Self.diagnostic?("[store] fresh shell \(ms) ms after \(m.reason)") }
        if stream && !m.stream { m.stream = true; Self.diagnostic?("[store] live stream \(ms) ms after \(m.reason)") }
        latencyMark = (m.shell && m.stream) || ms > 60_000 ? nil : m
    }

    /// The event stream ended. Over Fondation Connect it usually comes back within a few hundred
    /// milliseconds (the loop retries at once): only a stream still missing after
    /// `staleGraceSeconds` turns the shown state stale ("Reconnecting").
    private func streamDropped() {
        staleGrace?.cancel()
        staleGrace = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(Self.staleGraceSeconds * 1000)))
            guard !Task.isCancelled, let self, !self.isRealtimeStreaming else { return }
            self.shellIsStale = self.shell != nil
        }
    }

    /// Which interfaces a network path uses, to tell a real move (Wi-Fi to cellular) from an
    /// update that changes nothing for open sockets.
    nonisolated static func interfaceSignature(wifi: Bool, wired: Bool, cellular: Bool, other: Bool) -> String {
        "\(wifi ? "w" : "")\(wired ? "e" : "")\(cellular ? "c" : "")\(other ? "o" : "")"
    }

    /// Whether a path change leaves the event stream on a dead socket: the daemon is remote and
    /// the interfaces changed.
    nonisolated static func pathChangeKillsStream(base: URL, previous: String?, now: String) -> Bool {
        guard let previous, previous != now else { return false }
        let host = base.host()?.lowercased() ?? ""
        return !(host == "127.0.0.1" || host == "localhost" || host == "::1")
    }

    /// A ping that got no pong in time still proves the stream alive when frames arrived meanwhile.
    nonisolated static func streamAliveDespiteLatePong(bytesBefore: Int?, bytesNow: Int) -> Bool {
        guard let bytesBefore else { return false }
        return bytesNow != bytesBefore
    }

    /// Sends a WebSocket ping; false when no pong comes back within `timeout`.
    nonisolated static func ping(_ task: URLSessionWebSocketTask, timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let once = PingOnce()
            task.sendPing { err in if once.claim() { cont.resume(returning: err == nil) } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if once.claim() { cont.resume(returning: false) }
            }
        }
    }

    private func startLifecycleObservers() {
        guard lifecycleObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        var names: [(NotificationCenter, Notification.Name)] = [(nc, .fondationTransportOnline)]
        #if canImport(UIKit) && !os(watchOS)
        names.append((nc, UIApplication.didBecomeActiveNotification))
        #elseif canImport(AppKit)
        names.append((NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification))
        #endif
        lifecycleObservers.append(contentsOf: ShellCacheWriter.observeAppExit())
        for (center, name) in names {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let port = note.userInfo?["port"] as? UInt16
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // A tunnel to another machine coming online does not concern this store.
                    if name == .fondationTransportOnline, let port, self.baseURL.port.map(UInt16.init) != port { return }
                    self.kickSync(reason: name.rawValue)
                }
            })
        }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] p in
            let ok = p.status == .satisfied
            let interfaces = Self.interfaceSignature(wifi: p.usesInterfaceType(.wifi), wired: p.usesInterfaceType(.wiredEthernet),
                                                     cellular: p.usesInterfaceType(.cellular), other: p.usesInterfaceType(.other))
            Task { @MainActor in
                guard let self else { return }
                let previous = self.lastPathInterfaces
                defer { self.lastPathSatisfied = ok; self.lastPathInterfaces = interfaces }
                guard ok, self.lastPathSatisfied != nil else { return }
                // Moved to another interface (Wi-Fi to cellular, VPN up): a socket to a remote
                // daemon is bound to the old one and is dead, so reopen it now instead of waiting
                // for a ping to time out. A loopback daemon (the Mac's own, or the Fondation
                // Connect tunnel, which handles the path change itself) is not affected.
                if Self.pathChangeKillsStream(base: self.baseURL, previous: previous, now: interfaces),
                   let task = self.wsTask {
                    Self.diagnostic?("[store] network interface changed: reopening the event stream")
                    task.cancel(with: .abnormalClosure, reason: nil)
                }
                // Network back, or moved to another interface: sockets on the old one are dead.
                self.kickSync(reason: "path")
            }
        }
        m.start(queue: DispatchQueue(label: "fondation.store.path"))
        pathMonitor = m
    }

    /// The sync loop runs (it retries on its own; `kickSync` hurries it).
    public var isSyncing: Bool { syncLoopTask != nil }

    /// Tests: cuts the event stream as a lost tunnel session does.
    func cutStreamForTesting() { wsTask?.cancel(with: .abnormalClosure, reason: nil) }

    public func stopSync() {
        syncLoopTask?.cancel()
        syncLoopTask = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        isRealtimeStreaming = false
    }

    public func reconnect(to newURL: URL) {
        // The same daemon on another port (the Mac relaunched it) keeps what is on screen (issue #8).
        let changed = !DaemonIdentity.same(newURL, baseURL)
        baseURL = newURL
        stopSync()
        if changed {
            // Nouvel environnement : on n'affiche que son propre cache, marqué périmé.
            isConnected = false
            lastError = nil
            hasAttemptedConnection = false
            failedAttempts = 0
            didAutoSelect = false
            currentPage = nil
            recentPages = RecentThreadPages()
            settledThreads = []
            settledLoaded = false
            // Command ids belong to the daemon that was left: its outputs cannot be shown again.
            commandOutputFlush?.cancel()
            commandOutputFlush = nil
            commandOutputBuffer.removeAll()
            commandOutputs = [:]
            // Bots belong to the daemon that was left.
            resetBotsState()
            // And the active threads paged past its shell (an in-flight run is cancelled).
            resetActivePaging()
            // So do the side chat, the streamed replies and the refreshes asked by its event stream:
            // kept, they showed the old daemon's conversation and ran its refreshes against the new one.
            sideChatThreadId = nil
            sideChatPage = nil
            streamVersions = [:]
            streamResyncAt = [:]
            TimelineLiveStream.shared.retain(threads: [])
            refreshRunner?.cancel()
            refreshRunner = nil
            pendingRefresh = PendingRefresh()
            earlierLoads = []
            resetThreadLoadRetry(for: nil)
            cacheURL = Self.shellCacheURL(for: newURL)
            loadCachedShell()
            extensionsEnvironmentChanged()
        }
        startSync()
    }

    /// Everything shown besides the shell, refreshed after each (re)connect.
    private func refreshSecondary() async {
        async let p: () = refreshProviders()
        async let s: () = refreshSettings()
        // The open thread first: it is what the user is looking at.
        if let tid = selectedThreadId {
            await loadThread(tid)
        }
        if let pid = activeProject?.id {
            await refreshProjectContext(projectId: pid)
        }
        await refreshGrantedScopes() // what this connection may do (composer, approvals)
        // Lists that live beside the shell: changes made while this store was offline.
        if settledLoaded { await refreshSettledThreads() }
        await refreshArchivedThreadIds()
        _ = await (p, s)
        // Last, at low cost: the recent threads not opened yet, so they open from disk next time
        // the connection is down.
        await preloadRecentThreads()
        // App start and reconnect: list the models again at each provider, past the daemon cache,
        // at most every 10 minutes (an ACP probe starts the agent for a few seconds).
        if lastModelsRefresh.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
            lastModelsRefresh = Date()
            Task { await refreshModels() }
        }
    }

    /// Runs the refreshes the event stream asks for, one at a time and outside the receive loop.
    /// Before, each event awaited a shell fetch and a thread page in the loop: over Fondation
    /// Connect a burst of events queued up and the phone fell seconds behind the Mac. Requests
    /// that arrive while one runs are merged into the next run.
    func requestRefresh(_ update: (inout PendingRefresh) -> Void) {
        update(&pendingRefresh)
        guard refreshRunner == nil else { return }
        refreshRunner = Task { [weak self] in
            while let me = self, !me.pendingRefresh.isEmpty, !Task.isCancelled {
                let p = me.pendingRefresh
                me.pendingRefresh = PendingRefresh()
                if p.shell { await me.refreshShell() }
                if p.settled && me.settledLoaded { await me.refreshSettledThreads() }
                if p.thread {
                    if let tid = me.selectedThreadId { await me.loadThread(tid, includeDiff: p.diff, select: false) }
                    if let stid = me.sideChatThreadId { await me.loadSideChat(stid) }
                }
            }
            self?.refreshRunner = nil
        }
    }

    /// Whether a thread event can change the Settled list: the thread is settled now, was
    /// listed there, or is gone.
    func eventTouchesSettled(_ type: String, _ ev: [String: Any]) -> Bool {
        guard settledLoaded else { return false }
        if type == "thread_deleted" || type == "project_deleted" { return true }
        guard type == "thread_upserted" else { return false }
        if ev["settled_at_ms"] is NSNumber { return true }
        let id = (ev["id"] as? String) ?? ""
        return settledThreads.contains { $0.id == id }
    }

    private func runWebSocketLoop() async {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return }
        comps.scheme = (baseURL.scheme == "https") ? "wss" : "ws"
        comps.path = "/ws-json"
        // Streaming replies as appended text (`stream_append`). An older daemon ignores the parameter
        // and keeps sending whole items, which are still handled below.
        if !ChatPerfFlags.streamBaseline {
            comps.queryItems = (comps.queryItems ?? []) + [URLQueryItem(name: "stream_deltas", value: "1")]
        }
        guard let wsURL = comps.url else { return }

        // The upgrade carries the credential: this Mac's API token, or the client token of a
        // daemon paired over the network (SEC1).
        var wsRequest = URLRequest(url: wsURL)
        localAuth.authorize(&wsRequest)
        let task = session.webSocketTask(with: wsRequest)
        // The default (1 MiB) refused a large `shell` frame and the stream reconnected forever.
        task.maximumMessageSize = StreamFrameLimit.maxBytes
        self.wsTask = task
        task.resume()
        self.isRealtimeStreaming = true
        // Keepalive: a stream that stops answering is closed, which ends the receive loop below
        // and starts a reconnect (with a fresh snapshot, so nothing is missed).
        let pinger = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.streamPingEvery))
                if Task.isCancelled { return }
                let before = self?.wsBytesReceived
                if await Self.ping(task, timeout: Self.streamPingTimeout) { continue }
                guard let self, self.wsTask === task else { return }
                // Frames kept arriving while the pong was late (a big burst on a slow link, the
                // pong queued behind it): the stream is alive, do not cut it.
                if Self.streamAliveDespiteLatePong(bytesBefore: before, bytesNow: self.wsBytesReceived) { continue }
                Self.diagnostic?("[store] stream did not answer a ping within \(Int(Self.streamPingTimeout)) s: reopening")
                FondationLog.notice(.network, "ws.ping_timeout")
                task.cancel(with: .abnormalClosure, reason: nil)
                return
            }
        }
        defer { pinger.cancel() }

        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                noteLatency(stream: true)
                staleGrace?.cancel()
                switch message {
                case .string(let text):
                    wsBytesReceived &+= text.utf8.count
                    // PERF3: parsed off the main actor; awaited in turn, so frames keep their order.
                    if let frame = await DecodedWireFrame.decodeOffMain(Data(text.utf8)) { await acceptWireFrame(frame) }
                case .data(let data):
                    wsBytesReceived &+= data.count
                    if let frame = await DecodedWireFrame.decodeOffMain(data) { await acceptWireFrame(frame) }
                @unknown default:
                    break
                }
            } catch {
                // Flux coupé : le démon est peut-être mort. L'état devient périmé s'il ne revient
                // pas vite (`streamDropped`), sans faire clignoter « Reconnecting » pour une coupure
                // que le tunnel répare en quelques centaines de millisecondes.
                // A frame over the size limit is said once, not hidden behind a silent reconnect loop.
                if !Task.isCancelled, !StreamFrameLimit.reported,
                   StreamFrameLimit.isMessageTooLarge(error, closeCode: task.closeCode) {
                    StreamFrameLimit.reported = true
                    let message = StreamFrameLimit.message(error)
                    lastError = message
                    Self.diagnostic?("[store] \(message)")
                    NSLog("[FondationStore] %@", message)
                }
                if !Task.isCancelled {
                    FondationLog.failure(.network, "ws.receive", error)
                    streamDropped()
                }
                break
            }
        }
        task.cancel(with: .normalClosure, reason: nil)
        // A newer loop may own the stream now (startSync called again): leave its state alone.
        guard self.wsTask === task else { return }
        flushWireDeltas()
        self.wsTask = nil
        self.isRealtimeStreaming = false
    }

    /// Streaming deltas: synchronous, so a batch lands in one main-actor turn.
    func applyStreamingDelta(_ frame: DecodedWireFrame) {
        let payload = frame.payload
        switch frame.type {
        case "event_delta":
            guard let ev = frame.event else { return }
            // A finished command shows all of its output at once, not at the next flush.
            if let kind = ev["kind"] as? [String: Any], let cid = kind["command_id"] as? String,
               kind["exit_code"] is NSNumber {
                commandOutputBuffer.finish(cid)
                if commandOutputBuffer.hasPending { flushCommandOutputs() }
            }
            // Perf: the event carries the item; refetch the page only when it cannot be placed.
            if !applyStreamedItem(ev) { requestRefresh { $0.thread = true } }

        case "stream_append":
            if let gap = applyStreamAppend(payload) { requestStreamResync(gap) }

        case "terminal_grid_diff":
            applyTerminalGridDiff(payload)

        case "command_output_chunk":
            if let cid = payload["command_id"] as? String,
               let bytes = payload["data"] as? [Int] {
                commandOutputBuffer.append(bytes.map { UInt8(clamping: $0) }, to: cid)
                scheduleCommandOutputFlush()
            }

        default:
            break
        }
    }

    func applyWireFrame(_ frame: DecodedWireFrame) async {
        switch frame.type {
        case "shell":
            if let snap = frame.shell {
                self.shell = shellArrived(snap)
                self.shellSourceURL = baseURL
                self.shellIsStale = false
                self.isConnected = true
                writeShellCache(snap)
                // The daemon sends a shell when the stream (re)subscribes and when it had to
                // skip events: reload the open thread and the Settled list so nothing that
                // happened in between is missing (no gap between the initial fetch and the
                // subscription).
                requestRefresh { $0.thread = true; $0.settled = true }
                // Bot events are live only (sequence 0): fetch the bots missed meanwhile.
                requestBotsRefresh()
                extensionsStreamOpened()
            }

        case "event_delta":
            guard let ev = frame.event, let evType = frame.eventType else { return }
            switch evType {
            case "project_upserted", "project_deleted", "thread_upserted", "thread_deleted":
                let settled = eventTouchesSettled(evType, ev)
                // Perf: another thread's run state change does not reload the open thread and its diff.
                let shown = evType != "thread_upserted" || Self.eventShowsThread(ev, selectedThreadId, sideChatThreadId)
                if evType == "thread_upserted" { applyStreamedThread(ev) }
                requestRefresh {
                    $0.shell = true
                    if shown {
                        $0.thread = true
                        $0.diff = true
                    }
                    if settled { $0.settled = true }
                }
                await noteArchiveEvent(evType, ev)
            case "thread_truncated":
                // A checkpoint revert made elsewhere (another device, an agent): the cut items go
                // now, and the reload cannot bring them back as "newer" stream items.
                if let tid = ev["thread_id"] as? String, let from = (ev["from_ordinal"] as? NSNumber)?.uint64Value {
                    applyTruncation(threadId: tid, from: from)
                    if tid == selectedThreadId || tid == sideChatThreadId { requestRefresh { $0.thread = true; $0.diff = true } }
                }
            case "bot.updated", "bot.journal", "bot.deleted", "bots.stopped", "bots.screen":
                applyBotEvent(evType, ev)
            default:
                applyExtensionEvent(evType, ev)
            }

        case "terminal_snapshot_data":
            if let snap = frame.terminalSnapshot { terminalSnapshots[snap.terminalId] = snap }

        default:
            break
        }
    }

    /// Asks the daemon for the next snapshot of `itemId` whole: an append did not fit the text held here.
    func requestStreamResync(_ itemId: String) {
        streamVersions[itemId] = nil
        let now = Date()
        if let last = streamResyncAt[itemId], now.timeIntervalSince(last) < 1 { return }
        streamResyncAt[itemId] = now
        if streamResyncAt.count > 64 { streamResyncAt = streamResyncAt.filter { now.timeIntervalSince($0.value) < 10 } }
        guard let task = wsTask else { return }
        let frame: [String: Any] = ["protocol_version": 2, "request_id": NSNull(),
                                    "payload": ["frame": "stream_resync", "item_id": itemId]]
        guard let data = try? JSONSerialization.data(withJSONObject: frame),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { error in
            if let error { FondationLog.failure(.network, "ws.stream_resync.send", error) }
        }
    }

    /// Publishes buffered command output after `CommandOutputBuffer.flushInterval`; chunks that
    /// arrive meanwhile join the same write.
    private func scheduleCommandOutputFlush() {
        guard commandOutputFlush == nil else { return }
        commandOutputFlush = Task { [weak self] in
            try? await Task.sleep(for: CommandOutputBuffer.flushInterval)
            guard !Task.isCancelled else { return }
            self?.flushCommandOutputs()
        }
    }

    /// Writes buffered command output to `commandOutputs` now, in one assignment.
    func flushCommandOutputs() {
        commandOutputFlush?.cancel()
        commandOutputFlush = nil
        var outputs = commandOutputs
        if commandOutputBuffer.flush(into: &outputs) { commandOutputs = outputs }
    }

    // ── Core Shell & Thread Operations ──

    public func refreshShell() async {
        let base = baseURL
        do {
            let (data, resp) = try await session.data(from: base.appendingPathComponent("api/shell"))
            // The environment was switched meanwhile (another paired Mac): the answer of the one
            // left is neither shown nor written to the new one's shell cache.
            guard base == baseURL else { return }
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if clientTokenRefused(status: code) { return } // the Mac removed this device
                shellRefreshFailed("The server answered with HTTP \(code).")
                return
            }
            let snap = try JSONDecoder().decode(ShellSnapshot.self, from: data)
            self.shell = shellArrived(snap)
            self.shellSourceURL = baseURL
            self.shellIsStale = false
            self.isConnected = true
            self.lastError = nil
            self.hasAttemptedConnection = true
            self.failedAttempts = 0
            noteLatency(shell: true)
            writeShellCache(snap)
            // Auto-sélection uniquement au premier chargement : ensuite nil = brouillon "nouveau thread".
            if !self.didAutoSelect, let c = self.cacheSelectedId, self.selectedThreadId == c,
               !snap.activeThreads.contains(where: { $0.id == c }) {
                self.selectedThreadId = nil
            }
            if self.selectedThreadId == nil && !self.didAutoSelect && !self.draftRequested {
                self.selectedThreadId = snap.activeThreads.first(where: { $0.isSideChat != true })?.id
            }
            self.didAutoSelect = true
        } catch {
            if base == baseURL { shellRefreshFailed(FondationErrorText.describe(error)) }
        }
    }

    /// A shell refresh failed. While the event stream is live (it answers pings, so the daemon
    /// is reachable), one failed `api/shell` call, such as a timeout over a relay or a call made
    /// after an action, must not mark the environment offline: nothing would set it back until
    /// the stream drops, and every screen gated on `isConnected` (Usage, task editor) would show
    /// "Connect an environment" while chats keep working. The sync loop calls this with the
    /// stream down, where the failure does mean the daemon is unreachable.
    private func shellRefreshFailed(_ message: String) {
        guard Self.shellFailureMeansOffline(streamLive: isRealtimeStreaming && wsTask != nil) else { return }
        markUnreachable(message)
    }

    /// Whether a failed `api/shell` call marks the environment offline (see `shellRefreshFailed`).
    nonisolated static func shellFailureMeansOffline(streamLive: Bool) -> Bool { !streamLive }

    public func refreshSettledThreads() async {
        let base = baseURL
        if let (data, _) = try? await session.data(from: base.appendingPathComponent("api/shell/archived")),
           base == baseURL, let list = try? JSONDecoder().decode([ThreadSummary].self, from: data) {
            settledLoaded = true
            if settledThreads != list { settledThreads = list }
        }
    }

    /// [threads-A] Page de fils réglés plus anciens (Arrange threads « Show more ») ; nil si le démon échoue.
    public func fetchSettledPage(offset: Int, limit: Int) async -> [ThreadSummary]? {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/shell/archived"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "offset", value: "\(offset)"), URLQueryItem(name: "limit", value: "\(limit)")]
        guard let url = comps?.url, let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode([ThreadSummary].self, from: data)
    }

    /// Loads a thread's page. `select`: navigation, the thread becomes the open one. False: a reload
    /// after an action (send, steer, stop, approval, retry...), which never changes the open thread
    /// and does nothing unless `threadId` is the one shown: sending in A then opening B used to pull
    /// the view back to A, and the next message went to A. An earlier window (`beforeOrdinal`) never
    /// selects either.
    public func loadThread(_ threadId: String, includeDiff: Bool = true, beforeOrdinal: UInt64? = nil, select: Bool = true) async {
        if select && beforeOrdinal == nil {
            if threadLoadBackoffThread != threadId { resetThreadLoadRetry(for: threadId) }
            selectedThreadId = threadId
            loadFollowUpsOnce(threadId)
        } else if selectedThreadId != threadId {
            return
        }
        // The same earlier window asked again while it is on its way (double tap, preload): dropped.
        let earlierKey = beforeOrdinal.map { "\(threadId):\($0)" }
        if let earlierKey {
            guard !earlierLoads.contains(earlierKey) else { return }
            earlierLoads.insert(earlierKey)
        }
        defer { if let earlierKey { earlierLoads.remove(earlierKey) } }
        if beforeOrdinal == nil, showCreatingPage(threadId) { return } // the host does not have it yet: nothing to ask
        // Offline-first: the transcript this device last saw shows at once, the daemon's page follows.
        if beforeOrdinal == nil { showCachedPage(threadId: threadId) }
        do {
            var comps = URLComponents(url: baseURL.appendingPathComponent("api/threads/\(threadId)"), resolvingAgainstBaseURL: false)
            if let bo = beforeOrdinal {
                comps?.queryItems = [URLQueryItem(name: "before_ordinal", value: "\(bo)"), URLQueryItem(name: "limit", value: "80")]
            }
            guard let url = comps?.url else { return }
            #if DEBUG
            // [threads-B] Test hook (Debug only): hold the first page so "Opening thread…" can be captured.
            if beforeOrdinal == nil, let ms = ProcessInfo.processInfo.environment["FONDATION_TEST_THREAD_LOAD_DELAY_MS"]
                ?? UserDefaults.standard.string(forKey: "FONDATION_TEST_THREAD_LOAD_DELAY_MS"), let v = UInt64(ms), v > 0,
               currentPage?.thread.id != threadId {
                try? await Task.sleep(nanoseconds: v * 1_000_000)
            }
            #endif
            let (data, resp) = try await session.data(from: url)
            // Thread absent du démon (id resté dans les préférences, thread supprimé) : pas d'erreur de
            // décodage affichée, l'app revient à la liste (notification `fondationThreadNotFound`).
            if let http = resp as? HTTPURLResponse, http.statusCode == 404 {
                if selectedThreadId == threadId { selectedThreadId = nil; currentPage = nil }
                forgetCachedPage(threadId: threadId)
                if threadLoadFailure?.threadId == threadId { threadLoadFailure = nil }
                NotificationCenter.default.post(name: .fondationThreadNotFound, object: threadId)
                return
            }
            let page = try await Self.decodePage(data)
            // The user opened another thread while this page was on its way.
            guard selectedThreadId == threadId else { return }
            if beforeOrdinal != nil, let existing = currentPage, existing.thread.id == threadId {
                self.currentPage = Self.mergingEarlier(page, into: existing)
            } else {
                self.currentPage = settlingFirstMessage(keepingOlderWindows(Self.keepingNewerItems(page, over: currentPageIsCached ? nil : currentPage)))
            }
            if beforeOrdinal == nil { threadPageLoaded(threadId) }
            if includeDiff {
                await refreshDiff(threadId: threadId)
            }
        } catch {
            lastError = FondationErrorText.describe(error)
            if beforeOrdinal == nil { threadPageLoadFailed(threadId, message: FondationErrorText.describe(error)) }
        }
    }

    /// Recharge le side chat le plus récent rattaché à `parentThreadId` (après relancement de l'app).
    public func restoreSideChat(parentThreadId: String) async {
        if let cur = sideChatPage?.thread, cur.parentThreadId == parentThreadId { return }
        var candidates = (shell?.activeThreads ?? []).filter { $0.isSideChat == true && $0.parentThreadId == parentThreadId }
        if candidates.isEmpty,
           let (data, _) = try? await session.data(from: baseURL.appendingPathComponent("api/threads/\(parentThreadId)/family")),
           let family = try? JSONDecoder().decode([ThreadSummary].self, from: data) {
            candidates = family.filter { $0.isSideChat == true && $0.parentThreadId == parentThreadId }
        }
        if let latest = candidates.max(by: { $0.lastSeq < $1.lastSeq }) {
            await loadSideChat(latest.id)
        } else {
            sideChatThreadId = nil
            sideChatPage = nil
        }
    }

    public func loadSideChat(_ threadId: String) async {
        sideChatThreadId = threadId
        if let (data, _) = try? await session.data(from: baseURL.appendingPathComponent("api/threads/\(threadId)")),
           let page = try? JSONDecoder().decode(TimelinePage.self, from: data),
           // Another side chat was opened (or the panel closed) while this one was on its way.
           sideChatThreadId == threadId {
            sideChatPage = page
        }
    }

    /// Options du panneau Diff (portée, cible de comparaison, espaces ignorés).
    /// `diffScope` : "changes" | "uncommitted" | "turn" | "commits". `diffBase` : "auto" ou une ref.
    public var diffScope: String = "changes"
    public var diffBase: String = "auto"
    public var diffIgnoreWhitespace = false
    /// Base réellement utilisée par le daemon pour le dernier diff (en-tête `x-fondation-diff-base`).
    public var diffBaseLabel: String?

    /// Rafraîchit le diff. Sans `baseRef`, applique les options du panneau (`diffScope`, `diffBase`,
    /// `diffIgnoreWhitespace`) ; avec `baseRef`, compare l'arbre de travail à cette ref.
    public func refreshDiff(threadId: String, baseRef: String? = nil) async {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/threads/\(threadId)/diff"), resolvingAgainstBaseURL: false)
        if let baseRef {
            comps?.queryItems = [URLQueryItem(name: "base", value: baseRef)]
        } else {
            comps?.queryItems = [
                URLQueryItem(name: "scope", value: diffScope),
                URLQueryItem(name: "base", value: diffBase),
                URLQueryItem(name: "ignore_ws", value: diffIgnoreWhitespace ? "true" : "false"),
            ]
        }
        if baseRef == nil { diffLoading = true }
        var loaded = false
        if let url = comps?.url,
           let (diffData, resp) = try? await session.data(from: url),
           let diffs = try? JSONDecoder().decode([DiffFile].self, from: diffData) {
            self.currentDiffs = diffs
            loaded = true
            if let http = resp as? HTTPURLResponse {
                self.diffBaseLabel = http.value(forHTTPHeaderField: "x-fondation-diff-base")
            }
        }
        if baseRef == nil { diffLoading = false; diffLoadFailed = !loaded }
        await refreshViewedFiles(threadId: threadId)
    }

    public func toggleFileViewed(filePath: String) async {
        guard let tid = selectedThreadId else { return }
        let next = !viewedFiles.contains(filePath)
        if next { viewedFiles.insert(filePath) } else { viewedFiles.remove(filePath) }
        _ = await postJSON("api/threads/\(tid)/viewed", body: ["file_path": filePath, "viewed": next])
    }

    /// Préfixe de `commandOutputErrors` quand le daemon n'a plus la sortie (suivi de `kept_since_ms`).
    public static let commandOutputGonePrefix = "fondation.output-gone:"

    public func fetchCommandOutput(commandId: String) async {
        do {
            let (data, resp) = try await session.data(from: baseURL.appendingPathComponent("api/command-output/\(commandId)"))
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                commandOutputErrors[commandId] = (obj?["error"] as? String) ?? "HTTP \(http.statusCode)"
                return
            }
            // [ios-parity2] Sortie gardée en mémoire par le daemon : absente pour une commande d'avant son démarrage.
            if obj?["available"] as? Bool == false, let since = (obj?["kept_since_ms"] as? NSNumber)?.int64Value {
                commandOutputErrors[commandId] = Self.commandOutputGonePrefix + String(since)
                commandOutputBuffer.set("", for: commandId)
                flushCommandOutputs()
                return
            }
            if let output = obj?["output"] as? String {
                commandOutputErrors[commandId] = nil
                commandOutputBuffer.set(output, for: commandId)
                flushCommandOutputs()
            }
        } catch {
            commandOutputErrors[commandId] = error.localizedDescription
        }
    }

    // ── Dispatch Commands ──

    public func createProject(name: String, rootPath: String) async {
        let pid = "prj_\(UUID().uuidString.prefix(8).lowercased())"
        await postDispatch(failure: "Couldn't add the project", [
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
        isSideChat: Bool = false,
        parentThreadId: String? = nil,
        threadId: String? = nil,
        idempotencyKey: String? = nil,
        select: Bool = true
    ) async -> String {
        // `threadId` and `idempotencyKey`: those a device kept for a create it sends again (pending
        // tasks outbox), so a retry whose first answer was lost does not make a second thread.
        // `select` false: created in the background, the open thread does not change.
        let tid = threadId ?? "thr_\(UUID().uuidString.prefix(8).lowercased())"
        createThreadFailure = nil
        lastCreateThreadStatus = 0
        let reply = await postCreateThread(id: tid, projectId: projectId, title: title, provider: provider, modelId: modelId,
                                           runtimeMode: runtimeMode, interactionMode: interactionMode, useWorktree: useWorktree,
                                           baseBranch: baseBranch, isSideChat: isSideChat, parentThreadId: parentThreadId,
                                           idempotencyKey: idempotencyKey)
        lastCreateThreadStatus = reply.status
        // [threads-B] A refused create_thread keeps its reason and the thread is not opened.
        if let failure = reply.failure {
            createThreadFailure = failure
            return tid
        }
        if isSideChat {
            sideChatThreadId = tid
            await loadSideChat(tid)
        } else if select {
            selectedThreadId = tid
            await refreshShell()
            await loadThread(tid)
        } else {
            await refreshShell()
        }
        return tid
    }

    /// `route`: the way the first try took (outbox), kept on a retry. The reply is that of this send, while
    /// `lastSendTurnStatus` and `sendTurnFailure` are those of the last one.
    @discardableResult
    public func sendTurn(
        text: String,
        threadId: String? = nil,
        attachments: [AssetRef] = [],
        provider: String? = nil,
        modelId: String? = nil,
        runtimeMode: String? = nil,
        interactionMode: String? = nil,
        effort: String? = nil,
        thinking: Bool? = nil,
        fastMode: Bool? = nil,
        agent: String? = nil,
        selects: [String: String]? = nil,
        runId: String? = nil,
        idempotencyKey: String? = nil,
        route: MessageRoute? = nil
    ) async -> OutboxReply {
        // Every send starts from a clean result, whatever path it takes (steer included): the outbox
        // and the composer read these right after, and a stale one deleted or pushed back a message.
        sendTurnFailure = nil
        lastSendTurnStatus = 0
        guard let tid = threadId ?? selectedThreadId,
              (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) else { return OutboxReply(status: 0) }

        lastLocalSend = LocalSend(threadId: tid, count: (lastLocalSend?.count ?? 0) + 1)
        // The thread the message goes to, not the one open (the outbox sends to any thread).
        let targetThread = (tid == sideChatThreadId) ? sideChatPage?.thread
            : (tid == selectedThreadId ? selectedThread : shell?.activeThreads.first { $0.id == tid })
        // If thread is already working, automatically steer or queue cleanly!
        // A message to another provider cannot be steered into the running session (the steer
        // dropped the switch): it goes out as a turn, which the daemon queues with its provider
        // and starts there, with the handoff, once the current turn ends.
        // A steer carries no attachments: a message with files goes out as a turn, which the
        // daemon queues behind the running one (before, the files were dropped).
        let switchesProvider = provider.map { !$0.isEmpty && $0 != targetThread?.providerInstanceId } ?? false
        // #11: the daemon picks Queue or Steer (shared setting, fixed rules); an older daemon
        // without the route keeps the paths below.
        var followUp: String?
        switch route {
        case .turn: break
        case .followUp(let mode): followUp = mode
        case nil: followUp = targetThread?.runState.isWorking == true && !switchesProvider ? "auto" : nil
        }
        if let followUp {
            let picked = FollowUpChoices(provider: provider, modelId: modelId, runtimeMode: runtimeMode, interactionMode: interactionMode, effort: effort, thinking: thinking, fastMode: fastMode, agent: agent, selects: selects)
            let sent = await sendFollowUp(threadId: tid, text: text, attachments: attachments, mode: followUp, clientMsgId: route == nil ? idempotencyKey : runId ?? idempotencyKey, choices: picked) // the client id is the run id of a queued message
            if !sent.unsupported {
                // No answer or a host error is not a refusal: the outbox keeps the message and tries again.
                let status = sent.record != nil ? 200 : OutboxSendOutcome.of(status: sent.status) == .retryLater ? sent.status : 409
                lastSendTurnStatus = status
                if tid == sideChatThreadId { await loadSideChat(tid) } else { await loadThread(tid, includeDiff: false, select: false) }
                return OutboxReply(status: status, failure: sent.failure)
            }
        }
        if followUp != nil, targetThread?.runState.isWorking == true, attachments.isEmpty {
            // Same result fields as a turn (`lastSendTurnStatus`, `sendTurnFailure`), and the same
            // idempotency key on a retry. A steer the provider cannot take is queued by the daemon.
            let reply = await postDispatchReportingRefusal([
                "type": "steer_run",
                "thread_id": tid,
                "steer_id": "str_\(UUID().uuidString.prefix(8).lowercased())",
                "text": text,
                "decline_pending_request": false
            ], idempotencyKey: idempotencyKey)
            if tid == sideChatThreadId {
                await loadSideChat(tid)
            } else {
                await loadThread(tid, includeDiff: false, select: false)
            }
            return reply
        }

        // A message the device queued offline keeps its run id and idempotency key across retries,
        // so a send whose answer was lost is not run twice by the daemon.
        let rid = runId ?? "run_\(UUID().uuidString.prefix(8).lowercased())"
        let attDicts: [[String: Any]] = attachments.map {
            ["hash_blake3": $0.hashBlake3, "filename": $0.filename, "mime": $0.mime, "size_bytes": $0.sizeBytes]
        }
        let reply = await postDispatchReportingRefusal([
            "type": "send_turn",
            "thread_id": tid,
            "run_id": rid,
            "text": text,
            "attachments": attDicts,
            "model_id": modelId as Any,
            "provider_instance_id": provider as Any,
            "runtime_mode": runtimeMode as Any,
            "interaction_mode": interactionMode as Any,
            "model_options": TurnModelOptionsPayload.json(effort: effort, thinking: thinking, fastMode: fastMode, agent: agent,
                                                          selects: selects) as Any
        ], idempotencyKey: idempotencyKey)
        if tid == sideChatThreadId {
            await loadSideChat(tid)
        } else {
            await loadThread(tid, includeDiff: false, select: false)
        }
        return reply
    }

    /// False when the daemon did not take the message: the caller gives its text back.
    @discardableResult
    public func queueTurn(threadId: String, text: String) async -> Bool {
        let rid = "run_\(UUID().uuidString.prefix(8).lowercased())"
        let ok = await postDispatch(failure: "Couldn't queue the message", [
            "type": "queue_turn",
            "thread_id": threadId,
            "run_id": rid,
            "text": text,
            "attachments": []
        ])
        await refreshShell()
        return ok
    }

    /// False when the daemon did not take the message: the caller gives its text back.
    @discardableResult
    public func steerRun(threadId: String, text: String, declinePending: Bool) async -> Bool {
        let ok = await postDispatch(failure: "Couldn't send the message", [
            "type": "steer_run",
            "thread_id": threadId,
            "steer_id": "str_\(UUID().uuidString.prefix(8).lowercased())",
            "text": text,
            "decline_pending_request": declinePending
        ])
        await loadThread(threadId, includeDiff: false, select: false)
        return ok
    }

    public func cancelRun(threadId: String) async {
        await postDispatch(failure: "Couldn't stop the run", [
            "type": "cancel_run",
            "thread_id": threadId,
            "reason": "user_stop"
        ])
        await loadThread(threadId, includeDiff: false, select: false)
    }

    public func updateThread(threadId: String, title: String? = nil, pinned: Bool? = nil, runtimeMode: String? = nil, interactionMode: String? = nil) async {
        await postDispatch(failure: "Couldn't update the chat", [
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
        await postDispatch(failure: "Couldn't update the chat", [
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

    /// [threads-A] Arrange threads : rangs manuels d'une section ("pinned" / "active").
    /// Renvoie false si le démon refuse (la feuille garde l'ordre précédent).
    @discardableResult
    public func reorderThreads(section: String, threadIds: [String]) async -> Bool {
        let envelope: [String: Any] = ["idempotency_key": "k_\(UUID().uuidString)",
                                       "command": ["type": "reorder_threads", "section": section, "thread_ids": threadIds]]
        let (status, _) = await postJSONWithStatus("api/dispatch", body: envelope)
        await refreshShell()
        return (200..<300).contains(status)
    }

    /// [threads-A] « Auto-settle behavior » : `disabled` = Never, false = Follow settings.
    public func setThreadAutoSettle(_ threadId: String, disabled: Bool) async {
        await postDispatch(failure: "Couldn't update the chat", ["type": "set_thread_auto_settle", "thread_id": threadId, "disabled": disabled])
        await refreshShell()
        await refreshSettledThreads()
    }

    public func deleteThread(_ threadId: String) async {
        await postDispatch(failure: "Couldn't delete the chat", ["type": "delete_thread", "thread_id": threadId])
        if selectedThreadId == threadId {
            selectedThreadId = nil
            currentPage = nil
        }
        await refreshShell()
    }

    public func forkThread(_ sourceId: String, upToOrdinal: UInt64? = nil) async {
        let newId = "thr_\(UUID().uuidString.prefix(8).lowercased())"
        await postDispatch(failure: "Couldn't fork the chat", [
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
        await postDispatch(failure: "Couldn't compact the chat", [
            "type": "trigger_compaction",
            "thread_id": threadId,
            "fork_session_id": "cmp_\(UUID().uuidString.prefix(8).lowercased())"
        ])
        await loadThread(threadId, includeDiff: false, select: false)
    }

    /// Checkpoint revert: files back to the checkpoint (git index untouched), timeline cut
    /// after it, counters updated, provider session rewound. The daemon answers once done.
    public func rollbackCheckpoint(threadId: String, checkpointId: String) async {
        let (status, data) = await postJSONWithStatus("api/threads/\(threadId)/checkpoints/\(checkpointId)/revert", body: [:])
        if status == 404 && data.isEmpty {
            // Older daemon without the route: the dispatch command restores in the background.
            await postDispatch(failure: "Couldn't restore the checkpoint", [
                "type": "rollback_checkpoint",
                "thread_id": threadId,
                "checkpoint_id": checkpointId,
                "provider_can_rollback": true
            ])
        } else if !(200..<300).contains(status) {
            // A refused or lost revert must not look done: the files were not restored.
            reportActionFailure("Couldn't restore the checkpoint", status: status, body: data, envelope: nil)
        } else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let from = (obj["truncated_from"] as? NSNumber)?.uint64Value {
            // Drop the reverted turns at once, before the reload from the daemon.
            applyTruncation(threadId: threadId, from: from)
        }
        await loadThread(threadId, includeDiff: true, select: false)
    }

    /// True when the daemon took the decision. A refusal is also shown in the action banner.
    @discardableResult
    public func respondApproval(threadId: String? = nil, requestId: String, mode: String, feedback: String? = nil) async -> Bool {
        guard let tid = threadId ?? selectedThreadId else { return false }
        let decision: Any
        switch mode {
        case "session": decision = "approve_session"
        case "always": decision = "approve_always"
        case "once": decision = "approve_once"
        default: decision = ["deny": ["feedback": feedback as Any]]
        }
        let (status, body) = await postJSONWithStatus("api/dispatch", body: [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": [
                "type": "respond_approval",
                "thread_id": tid,
                "request_id": requestId,
                "decision": decision
            ] as [String: Any]
        ])
        // A bot card answer refused for want of the local API token (I11, after one re-read and
        // retry): the daemon's text, as it is, where the thread shows refusals.
        if status == 401 { sendTurnFailure = Self.dispatchFailureMessage(status: status, body: body) }
        if !(200..<300).contains(status) {
            reportActionFailure(ApprovalScope(mode: mode)?.approves == true ? "Couldn't approve the request" : "Couldn't decline the request",
                                status: status, body: body, envelope: nil, requestId: requestId)
        }
        await loadThread(tid, includeDiff: false, select: false)
        return (200..<300).contains(status)
    }

    /// True when the daemon took the answer. On a refusal or a lost connection the files attached
    /// to the answer go back to the question's draft, so a retry sends them again.
    @discardableResult
    public func respondUserInput(threadId: String? = nil, requestId: String, answer: String) async -> Bool {
        guard let tid = threadId ?? selectedThreadId else { return false }
        // [wave19] Les fichiers joints à la réponse (vides pour « Dismiss »).
        let files = QuestionAnswerAttachments.shared.take(requestId)
        var cmd: [String: Any] = [
            "type": "respond_user_input",
            "thread_id": tid,
            "request_id": requestId,
            "answer": answer
        ]
        if !answer.isEmpty, !files.isEmpty {
            cmd["attachments"] = files.map {
                ["hash_blake3": $0.hashBlake3, "filename": $0.filename, "mime": $0.mime, "size_bytes": $0.sizeBytes] as [String: Any]
            }
        }
        let ok = await postDispatch(failure: answer.isEmpty ? "Couldn't dismiss the question" : "Couldn't send your answer", cmd, requestId: requestId)
        if !ok, !files.isEmpty { QuestionAnswerAttachments.shared.append(requestId, files) }
        await loadThread(tid, includeDiff: false, select: false)
        return ok
    }

    /// Transmet la valeur du secret au daemon (gardée en RAM côté daemon, jamais dans le journal).
    public func respondSecret(threadId: String? = nil, requestId: String, secretValue: String, saveToKeychain: Bool) async {
        guard let tid = threadId ?? selectedThreadId else { return }
        if saveToKeychain {
            KeychainVault.save(key: "secret_\(requestId)", value: secretValue)
        }
        _ = await postJSON("api/threads/\(tid)/requests/\(requestId)/secret", body: ["answer": ["type": "save", "secret": secretValue]])
        await loadThread(tid, includeDiff: false, select: false)
    }

    public func approvePlan(threadId: String? = nil, itemId: String, approved: Bool, feedback: String? = nil) async {
        guard let tid = threadId ?? selectedThreadId else { return }
        await postDispatch(failure: approved ? "Couldn't approve the plan" : "Couldn't send your feedback", [
            "type": "approve_plan",
            "thread_id": tid,
            "item_id": itemId,
            "approved": approved,
            "feedback": feedback as Any
        ])
        await loadThread(tid, includeDiff: false, select: false)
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
           let (data, _) = try? await daemonData(from: url),
           let list = try? JSONDecoder().decode([FileEntry].self, from: data) {
            fileEntries = list
        }
    }

    /// Liste un dossier sans toucher à l'état courant (arbre dépliable du panneau Files).
    public func listDirectory(projectId: String, path: String) async -> [FileEntry] {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/projects/\(projectId)/files"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "path", value: path)]
        guard let url = comps?.url,
              let (data, _) = try? await daemonData(from: url),
              let list = try? JSONDecoder().decode([FileEntry].self, from: data) else { return [] }
        return list.sorted { ($0.isDir ? 0 : 1, $0.name.lowercased()) < ($1.isDir ? 0 : 1, $1.name.lowercased()) }
    }

    public func readFile(projectId: String, path: String) async {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/projects/\(projectId)/file"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "path", value: path)]
        if let url = comps?.url,
           let (data, _) = try? await daemonData(from: url),
           let content = try? JSONDecoder().decode(FileContent.self, from: data) {
            selectedFileContent = content
        }
    }

    public func saveFile(projectId: String, path: String, content: String) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/projects/\(projectId)/file"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path, "content": content])
        _ = try? await daemonData(for: req)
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
           let (data, _) = try? await daemonData(from: url),
           let hits = try? JSONDecoder().decode([ContentSearchMatch].self, from: data) {
            fileSearchHits = hits
        }
    }

    /// Recherche de fichiers par nom dans tout le projet (panneau Files, "Search files").
    public func searchFiles(projectId: String, query: String, limit: Int = 200) async -> [FileEntry] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/projects/\(projectId)/files/search"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "limit", value: String(limit))]
        guard let url = comps?.url,
              let (data, _) = try? await daemonData(from: url),
              let list = try? JSONDecoder().decode([FileEntry].self, from: data) else { return [] }
        return list
    }

    /// Octets bruts d'un fichier du projet (aperçu d'images). nil si absent ou trop gros.
    public func readFileData(projectId: String, path: String) async -> Data? {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/projects/\(projectId)/file/raw"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "path", value: path)]
        guard let url = comps?.url,
              let (data, resp) = try? await daemonData(from: url),
              (resp as? HTTPURLResponse)?.statusCode ?? 200 < 300 else { return nil }
        return data
    }

    /// Chemin absolu d'un fichier du projet actif (Reveal in Finder, Open with).
    public func absolutePath(forProjectFile path: String) -> String? {
        guard let root = activeProject?.rootPath, !root.isEmpty else { return nil }
        return path.isEmpty ? root : (root as NSString).appendingPathComponent(path)
    }

    public func openInEditor(projectId: String) async {
        _ = await postJSON("api/projects/\(projectId)/open-editor", body: [:])
    }

    public func refreshGit(projectId: String) async {
        if let (d, _) = try? await daemonData(from: gitURL("api/projects/\(projectId)/git/status", projectId: projectId)),
           let st = try? JSONDecoder().decode(GitStatusInfo.self, from: d) {
            gitStatus = st
            gitStatusProjectId = projectId
        }
        if let (d, _) = try? await daemonData(from: gitURL("api/projects/\(projectId)/git/refs", projectId: projectId)),
           let refs = try? JSONDecoder().decode([GitBranchRef].self, from: d) {
            gitRefs = refs
            gitRefsProjectId = projectId
        }
        if let (d, _) = try? await daemonData(from: gitURL("api/projects/\(projectId)/git/commits", projectId: projectId)),
           let commits = try? JSONDecoder().decode([GitCommitInfo].self, from: d) {
            gitCommits = commits
        }
        if let (d, _) = try? await daemonData(from: gitURL("api/projects/\(projectId)/git/worktrees", projectId: projectId)),
           let wts = try? JSONDecoder().decode([WorktreeInfo].self, from: d) {
            worktrees = wts
        }
    }

    public func switchBranch(projectId: String, name: String) async {
        _ = await postGit("api/projects/\(projectId)/git/switch", projectId: projectId, body: ["name": name])
        await refreshGit(projectId: projectId)
    }

    public func createBranch(projectId: String, name: String) async {
        _ = await postGit("api/projects/\(projectId)/git/branch", projectId: projectId, body: ["name": name])
        await refreshGit(projectId: projectId)
    }

    public func gitPull(projectId: String) async {
        _ = await postGit("api/projects/\(projectId)/git/pull", projectId: projectId, body: [:])
        await refreshGit(projectId: projectId)
    }

    public func gitCommit(projectId: String, message: String) async {
        _ = await postGit("api/projects/\(projectId)/git/commit", projectId: projectId, body: ["message": message])
        await refreshGit(projectId: projectId)
        if let tid = selectedThreadId { await refreshDiff(threadId: tid) }
    }

    /// Pushes the project's branch. Nil when it was pushed, else why not: a caller that goes on
    /// (Commit & push, then create PR) must not report a push that failed as done.
    @discardableResult
    public func gitPush(projectId: String) async -> String? {
        let (status, data) = await postGit("api/projects/\(projectId)/git/push", projectId: projectId, body: [:])
        if status == 428,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let digest = obj["digest"] as? String,
           let hooks = obj["hooks"] as? [String] {
            pendingHookApproval = (projectId, digest, hooks)
            return "The push waits for your approval of the repository hooks."
        }
        await refreshGit(projectId: projectId)
        if (200..<300).contains(status) { return nil }
        // Shown in the action banner too, for the callers that do not wait for the answer.
        reportActionFailure("Push failed", status: status, body: data, envelope: nil)
        return Self.actionFailureMessage(status: status, body: data)
    }

    public func approvePushHooksAndRetry() async {
        guard let pending = pendingHookApproval else { return }
        pendingHookApproval = nil
        _ = await postGit("api/projects/\(pending.projectId)/git/approve-hooks", projectId: pending.projectId, body: ["digest": pending.digest])
        await gitPush(projectId: pending.projectId)
    }

    public func refreshPullRequestsAndIssues(projectId: String) async {
        if let (d, _) = try? await daemonData(from: gitURL("api/projects/\(projectId)/prs", projectId: projectId)),
           let prs = try? JSONDecoder().decode([PullRequestSummary].self, from: d) {
            pullRequests = prs
        }
        if let (d, _) = try? await daemonData(from: baseURL.appendingPathComponent("api/projects/\(projectId)/issues")),
           let iss = try? JSONDecoder().decode([IssueSummary].self, from: d) {
            issues = iss
        }
    }

    public func loadPullRequestDetail(projectId: String, number: UInt64) async {
        if let (d, _) = try? await daemonData(from: baseURL.appendingPathComponent("api/projects/\(projectId)/prs/\(number)")),
           let detail = try? JSONDecoder().decode(PullRequestDetail.self, from: d) {
            selectedPrDetail = detail
        }
    }

    /// Lit le détail d'une PR sans toucher `selectedPrDetail` (PR liées à la main).
    public func fetchPullRequestDetail(projectId: String, number: UInt64) async -> PullRequestDetail? {
        guard let (d, resp) = try? await daemonData(from: baseURL.appendingPathComponent("api/projects/\(projectId)/prs/\(number)")),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return try? JSONDecoder().decode(PullRequestDetail.self, from: d)
    }

    /// Fusion gardée : `expectedHeadSha` est la tête du détail affiché. Le daemon refuse (409)
    /// si elle manque ou si la PR a bougé ; le message est alors renvoyé pour l'afficher.
    @discardableResult
    public func mergePullRequest(projectId: String, number: UInt64, method: String = "squash", expectedHeadSha: String?) async -> String? {
        let (status, data) = await postJSONWithStatus("api/projects/\(projectId)/prs/\(number)/merge",
                                                      body: ["method": method, "expected_head_sha": expectedHeadSha ?? ""])
        await refreshPullRequestsAndIssues(projectId: projectId)
        if (200..<300).contains(status) { return nil }
        let text = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Couldn't complete the merge action" : text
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

    public func closeTerminal(terminalId: String) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/terminals/\(terminalId)"))
        req.httpMethod = "DELETE"
        _ = try? await daemonData(for: req)
        terminalSnapshots[terminalId] = nil
    }

    public func clearTerminal(terminalId: String) async {
        _ = await postJSON("api/terminals/\(terminalId)/clear", body: [:])
    }

    // ── Providers, Settings, MCP, Schedules, Peers, Devices, Preview, Assets, Diagnostics ──

    /// Last forced model listing (`refreshModels`) started after a connect.
    @ObservationIgnored private var lastModelsRefresh: Date?

    /// Delays before each `GET /api/providers` attempt: one try, then two retries with backoff.
    nonisolated static let providersRetryDelays: [Duration] = [.zero, .milliseconds(500), .milliseconds(1500)]

    /// `GET /api/providers`, retried with backoff (a slow or dropped call once left the picker empty).
    /// A failure keeps the list already shown (from memory or the per-daemon disk cache).
    public func refreshProviders() async {
        let base = baseURL
        for delay in Self.providersRetryDelays {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, base == baseURL else { return }
            if let (d, resp) = try? await daemonData(from: base.appendingPathComponent("api/providers")),
               (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
               let list = try? JSONDecoder().decode([ProviderInstanceStatus].self, from: d) {
                guard base == baseURL else { return }
                applyProviders(list)
                try? d.write(to: Self.providersCacheURL(for: base), options: .atomic)
                await refreshProviderAccounts()
                return
            }
        }
    }

    /// Relit les modèles chez chaque fournisseur, sans le cache du démon (`POST /api/providers/refresh` :
    /// sonde ACP `session/new`, `codex debug models`), puis met la liste à jour. Message d'erreur ou nil.
    @discardableResult
    public func refreshModels() async -> String? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/providers/refresh"))
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        do {
            let (d, resp) = try await daemonData(for: req)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return "HTTP \(http.statusCode)"
            }
            applyProviders(try JSONDecoder().decode([ProviderInstanceStatus].self, from: d))
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func applyProviders(_ list: [ProviderInstanceStatus]) {
        ProviderBrand.register(list)
        providers = list; MarkdownModelReferences.providers = list; MarkdownModelLabels.shared.version += 1
    }

    /// Last `GET /api/providers` body of one daemon, beside its shell cache.
    nonisolated static func providersCacheURL(for base: URL) -> URL {
        let shell = shellCacheURL(for: base)
        return shell.deletingLastPathComponent()
            .appendingPathComponent(shell.lastPathComponent.replacingOccurrences(of: "fondation-shell-cache-v3-", with: "fondation-providers-cache-v1-"))
    }

    /// Shows the cached providers of this daemon until the first refresh answers.
    private func loadCachedProviders() {
        guard let d = try? Data(contentsOf: Self.providersCacheURL(for: baseURL)),
              let list = try? JSONDecoder().decode([ProviderInstanceStatus].self, from: d) else { return }
        applyProviders(list)
    }

    public func refreshSettings() async {
        if let (d, _) = try? await daemonData(from: baseURL.appendingPathComponent("api/settings")),
           let s = try? JSONDecoder().decode(ServerSettings.self, from: d) {
            settings = s
        }
    }

    public func saveSettings(_ updated: ServerSettings) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/settings"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(updated)
        if let (d, _) = try? await daemonData(for: req),
           let saved = try? JSONDecoder().decode(ServerSettings.self, from: d) {
            settings = saved
        }
    }

    public func refreshAdminData() async {
        if let (d, _) = try? await daemonData(from: baseURL.appendingPathComponent("api/mcp-servers")),
           let list = try? JSONDecoder().decode([McpServerConfig].self, from: d) {
            mcpServers = list
        }
        if let (d, _) = try? await daemonData(from: baseURL.appendingPathComponent("api/schedules")),
           let list = try? JSONDecoder().decode([ScheduledTask].self, from: d) {
            schedules = list
        }
        if let (d, _) = try? await daemonData(from: baseURL.appendingPathComponent("api/peers")),
           let list = try? JSONDecoder().decode([PeerLink].self, from: d) {
            peers = list
        }
        if let (d, _) = try? await daemonData(from: baseURL.appendingPathComponent("api/diagnostics")),
           let diag = try? JSONDecoder().decode(DiagnosticsReport.self, from: d) {
            diagnostics = diag
        }
        if let (d, _) = try? await daemonData(from: baseURL.appendingPathComponent("api/pair")),
           let pair = try? JSONDecoder().decode(PairingResponse.self, from: d) {
            pairingInfo = pair
        }
    }

    public func addMcpServer(_ cfg: McpServerConfig) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/mcp-servers"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(cfg)
        _ = try? await daemonData(for: req)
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
        _ = try? await daemonData(for: req)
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
        if let (respData, _) = try? await daemonData(for: req),
           let ref = try? JSONDecoder().decode(AssetRef.self, from: respData) {
            return ref
        }
        return nil
    }

    /// [ios-screens] Envoi d'une pièce jointe avec progression.
    /// `progress` reçoit la part envoyée (0...1) ; nil en cas d'échec.
    public func uploadAttachment(filename: String, mime: String, data: Data,
                                 progress: @escaping @Sendable (Double) -> Void) async -> AssetRef? {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/assets"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "filename", value: filename), URLQueryItem(name: "mime", value: mime)]
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        guard let (respData, resp) = try? await session.upload(for: req, from: data, delegate: UploadProgressDelegate(progress)),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(AssetRef.self, from: respData)
    }

    public func search(_ query: String) async {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            searchResults = []
            return
        }
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/search"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = comps?.url else { return }
        if let (data, _) = try? await daemonData(from: url),
           let hits = try? JSONDecoder().decode([SearchHit].self, from: data) {
            searchResults = hits
        }
    }

    // ── Low-Level HTTP Helpers ──

    /// Like postDispatch, but keeps the daemon's refusal (HTTP 400 body) in `sendTurnFailure`.
    private func postDispatchReportingRefusal(_ command: [String: Any], idempotencyKey: String? = nil) async -> OutboxReply {
        let envelope: [String: Any] = ["idempotency_key": idempotencyKey ?? "k_\(UUID().uuidString)", "command": command]
        var (status, data) = await postJSONWithStatus("api/dispatch", body: envelope)
        // Relais instable : même clé d'idempotence, le daemon ignore un doublon déjà reçu.
        var tries = 0
        while (status == 0 || status >= 500), tries < 2 {
            tries += 1
            try? await Task.sleep(for: .milliseconds(800 * tries))
            (status, data) = await postJSONWithStatus("api/dispatch", body: envelope)
        }
        lastSendTurnStatus = status
        let failure = Self.dispatchFailureMessage(status: status, body: data)
        if let failure { sendTurnFailure = failure }
        return OutboxReply(status: status, failure: failure)
    }

    private func postJSON(_ path: String, body: [String: Any]) async -> Data {
        await postJSONWithStatus(path, body: body).1
    }

    func postJSONWithStatus(_ path: String, body: [String: Any]) async -> (Int, Data) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        if let (data, resp) = try? await daemonData(for: req),
           let http = resp as? HTTPURLResponse {
            return (http.statusCode, data)
        }
        return (0, Data())
    }
}

// ── Panneau Device : état lu et journal (routes /api/devices/{id}/detail, /events, /discovery) ──

public struct DeviceDiscovery: Codable, Sendable {
    public let devices: [DeviceInfo]
    public let warning: String?
}

public struct DeviceSettings: Codable, Sendable, Equatable {
    public var appearance: String?
    public var textSize: String?
    public var increaseContrast: Bool?
    public var reduceMotion: Bool?

    public init(appearance: String? = nil, textSize: String? = nil, increaseContrast: Bool? = nil, reduceMotion: Bool? = nil) {
        self.appearance = appearance
        self.textSize = textSize
        self.increaseContrast = increaseContrast
        self.reduceMotion = reduceMotion
    }

    enum CodingKeys: String, CodingKey {
        case appearance
        case textSize = "text_size"
        case increaseContrast = "increase_contrast"
        case reduceMotion = "reduce_motion"
    }
}

public struct DeviceDetail: Codable, Sendable, Equatable {
    public var settings: DeviceSettings
    public var foregroundApp: String?

    public init(settings: DeviceSettings, foregroundApp: String?) {
        self.settings = settings
        self.foregroundApp = foregroundApp
    }

    enum CodingKeys: String, CodingKey {
        case settings
        case foregroundApp = "foreground_app"
    }
}

public struct DeviceEvent: Codable, Identifiable, Sendable, Equatable {
    public let id: UInt64
    public let tsMs: UInt64
    public let summary: String
    public let ok: Bool

    enum CodingKeys: String, CodingKey {
        case id, summary, ok
        case tsMs = "ts_ms"
    }
}

public extension Notification.Name {
    /// Objet : l'id du thread que le démon ne connaît pas (réponse 404 de `api/threads/<id>`).
    static let fondationThreadNotFound = Notification.Name("fondation.thread.notFound")
}


/// Progression d'envoi d'une tâche URLSession (didSendBodyData).
final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    init(_ onProgress: @escaping @Sendable (Double) -> Void) { self.onProgress = onProgress }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        onProgress(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
}

/// One-shot latch for the ping continuation (pong and timeout race).
private final class PingOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
