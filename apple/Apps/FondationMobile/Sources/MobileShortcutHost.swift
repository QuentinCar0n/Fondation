import FondationKit
import FondationWidgetCore
import SwiftUI
import UIKit

// Siri, Shortcuts, the Action button, the controls and `fondation://` action links on iPhone and iPad
// (#3). The intents live in Apps/Shared/Intents and MobileShortcutIntents.swift. What they ask:
// - to open something: kept in PendingShortcutStore until the first screen is up, then run once by
//   MobileShortcutsRunner through the app's own navigation and composer inbox;
// - to send or answer: done here, with or without a screen, through the outboxes the screens use
//   (MobileThreadOutbox, MobilePendingTasks, MobileApprovalOutbox), so ids and retries are the same.

typealias AppShortcutHost = MobileShortcutHost

@MainActor
final class MobileShortcutHost {
    static let shared = MobileShortcutHost()

    /// The app's store once a screen exists. iOS also starts the process with no scene, for an intent.
    private weak var store: FondationStoreViewModel?
    private var headless: FondationStoreViewModel?
    private let pending = PendingShortcutStore()

    func attach(_ store: FondationStoreViewModel) {
        self.store = store
        headless = nil
    }

    var baseURL: URL { store?.baseURL ?? MobileActiveEnvironment.launchURL() }

    /// Why no request can reach a Mac at all, nil when one is worth trying.
    var blocked: ShortcutFailure? {
        let account = AccountStore.shared, defaults = UserDefaults.standard
        return Self.blocked(hasMac: !MobileEnvironmentStore.shared.saved.isEmpty || defaults.string(forKey: "FONDATION_DAEMON_URL") != nil,
                            signedIn: account.isSignedIn, accountReadable: account.unavailable == nil, connected: store?.isConnected == true,
                            url: baseURL, connectURLs: defaults.dictionary(forKey: "fondation.mobile.connectHosts") ?? [:])
    }

    nonisolated static func blocked(hasMac: Bool, signedIn: Bool, accountReadable: Bool, connected: Bool, url: URL,
                                    connectURLs: [String: Any]) -> ShortcutFailure? {
        if connected { return nil }
        if MobilePairingState.signedOut(url: url, connected: connected, signedIn: signedIn, accountReadable: accountReadable,
                                        connectURLs: connectURLs) { return .signedOut }
        return hasMac || signedIn ? nil : .notPaired
    }

    // MARK: Send

    /// A store that talks to the Mac: the app's, or one of its own when no screen exists.
    private func connectedStore() async -> FondationStoreViewModel? {
        let s: FondationStoreViewModel
        if let store { s = store } else if let headless, headless.baseURL == baseURL { s = headless } else {
            s = FondationStoreViewModel(baseURL: baseURL)
            s.draftRequested = true // never picks a chat on its own
            headless = s
        }
        let deadline = Date().addingTimeInterval(ShortcutService.patience)
        while true {
            // Read again even when it says connected: the app may have slept since.
            await s.refreshShell()
            if s.isConnected { return s }
            guard Date() < deadline, !Task.isCancelled else { return nil }
            try? await Task.sleep(for: .milliseconds(700))
        }
    }

    /// Seconds left to a send once the Mac answered (Shortcuts stops an action after about 30 s).
    private static let sendTime: TimeInterval = 14

    /// Success only once the Mac took the message. Without an answer it stays in the outbox with the same
    /// run id and key, and the same words sent again to the same chat are that message, not a second one.
    func send(_ text: String, chatId: String) async throws {
        let outbox = MobileThreadOutbox.shared
        func waiting() -> MobileThreadOutboxMessage? {
            outbox.messages.last { $0.threadId == chatId && $0.text == text && $0.sendState == .queued }
        }
        if waiting() == nil {
            outbox.enqueue(threadId: chatId, text: text, provider: nil, model: nil)
        }
        guard let id = waiting()?.id, let store = await connectedStore() else { throw ShortcutFailure.savedForLater }
        let refusedBefore = outbox.rejected[chatId]
        let done = await Self.repeatUntil(Self.sendTime, { !outbox.messages.contains { $0.id == id } }) {
            await outbox.flush(host: store, only: [chatId])
        }
        guard done else { throw ShortcutFailure.savedForLater }
        if let r = outbox.rejected[chatId], r != refusedBefore, r.text.hasSuffix(text) { throw ShortcutFailure.refused(r.reason) }
    }

    /// Creates a chat and sends its first message. Returns the chat's id.
    func start(_ text: String, projectId: String, agentId: String?, defaults: ShortcutDirectory.ProjectDefaults) async throws -> String {
        let tasks = MobilePendingTasks.shared
        let key = tasks.tasks.first { $0.kind == .queued && $0.projectId == projectId && $0.text == text }?.key
            ?? tasks.enqueue(projectId: projectId, text: text, provider: agentId ?? defaults.agentId,
                             model: agentId == nil || agentId == defaults.agentId ? defaults.modelId : nil,
                             runtimeMode: defaults.runtimeMode, useWorktree: false, baseBranch: nil)
        guard let chatId = tasks.ensureIds(key)?.threadId, let store = await connectedStore() else { throw ShortcutFailure.savedForLater }
        var refused: String?
        let done = await Self.repeatUntil(Self.sendTime, { refused != nil || !tasks.tasks.contains { $0.key == key } }) {
            guard !tasks.flushing else { return } // the app's own pass is sending it
            await tasks.flush(store: store)
            if let t = tasks.tasks.first(where: { $0.key == key }), t.created != true,
               OutboxSendOutcome.of(status: store.lastCreateThreadStatus) == .refused {
                refused = store.createThreadFailure ?? "the chat was not created."
            }
        }
        if let refused {
            tasks.remove(key)
            throw ShortcutFailure.refused(refused)
        }
        guard done else { throw ShortcutFailure.savedForLater }
        if let r = MobileThreadOutbox.shared.rejected[chatId], r.text == text { throw ShortcutFailure.refused(r.reason) }
        return chatId
    }

    /// Runs `step` about once a second until `done`, or false after `seconds`. A step that hangs on the
    /// network does not hold the answer: it goes on alone, and the message keeps its place.
    private static func repeatUntil(_ seconds: TimeInterval, _ done: () -> Bool, _ step: @escaping @MainActor () async -> Void) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !Task.isCancelled {
            var finished = false
            let job = Task { @MainActor in await step(); finished = true }
            while !finished, !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(80)) }
            if done() { return true }
            _ = job
            try? await Task.sleep(for: .seconds(1))
        }
        return done()
    }

    // MARK: Answer

    func answer(_ r: ShortcutRequest, allow: Bool) async -> ShortcutFailure? {
        let verb: ApprovalVerb = allow ? .allow : .notNow
        let outcome = await MobileApprovalOutbox.shared.answerNow(
            PendingApprovalAnswer(threadId: r.threadId, requestId: r.requestId, choice: verb.scope(for: .command), isBot: false,
                                  notificationId: "shortcut.\(r.requestId)", noticeKey: nil, summary: r.target ?? r.headline,
                                  machine: ShortcutDirectory.saved(for: baseURL)?.macName ?? "your Mac"))
        return ShortcutFailure.of(outcome)
    }

    // MARK: Open

    /// Plain "new chat" and "open chat" links keep their direct path (widgets, icon menu).
    func handles(_ link: ShortcutLink) -> Bool {
        switch link {
        case .newChat(let n): !n.isPlain
        case .chat(_, let text, let dictate): text != nil || dictate
        default: true
        }
    }

    /// Runs `link` on the next screen up: now when the app is in front, after the launch otherwise.
    func open(_ link: ShortcutLink) {
        if case .dictation(let action) = link { _ = FondationDictationBridge.handler?(action); return }
        pending.put(link)
    }

    private var running: Task<Void, Never>?

    /// Called by the runner once a screen can take the action. Takes it, so it runs once.
    func runPending(_ store: FondationStoreViewModel) {
        guard let link = pending.take() else { return }
        running?.cancel() // the newest press wins over one still on its way
        running = Task { await self.run(link, store: store) }
    }

    private func run(_ link: ShortcutLink, store: FondationStoreViewModel) async {
        switch link {
        case .newChat(let n):
            if let id = n.macId { switchMac(id, store: store) }
            if let id = n.agentId, let p = store.providers.first(where: { $0.instanceId == id }), let model = p.defaultModel ?? p.models.first?.id {
                UserDefaults.standard.set(model, forKey: "fondation.mobile.model") // as a pick in the composer
            }
            guard !n.dictate || !showRunningTake() else { return }
            let project = openDraft(n.projectId)
            await handOver(n.text, dictate: n.dictate, threadId: nil, projectId: project, store: store)
        case .chat(let id, let text, let dictate):
            guard !dictate || !showRunningTake() else { return }
            NotificationCenter.default.post(name: .mobileB2PushThread, object: id)
            await handOver(text, dictate: dictate, threadId: id, projectId: nil, store: store)
        case .project(let id):
            NotificationCenter.default.post(name: .mobileScreensProjectAdded, object: id)
        case .worktree(let path):
            let directory = try? await ShortcutService.known()
            if let chat = directory?.newestChat(inWorktree: path) {
                NotificationCenter.default.post(name: .mobileB2PushThread, object: chat.id)
            } else {
                MobileThreadPRLinks.alert("Couldn't open the worktree", directory == nil ? Self.words(.unreachable) : "No chat uses it any more.")
            }
        case .pullRequest(let number, let projectId):
            await waitUntil(ShortcutService.patience) { store.isConnected }
            guard !Task.isCancelled else { return }
            NotificationCenter.default.post(name: .mobileOpenThreadPR, object: nil,
                                            userInfo: ["number": number].merging(projectId.map { ["projectId": $0] } ?? [:]) { a, _ in a })
        case .approvals:
            do {
                // Oldest first; with nothing waiting the app stays where it is.
                guard let first = try await ShortcutService.directory().chats(.needsYou).min(by: { $0.updatedAtMs < $1.updatedAtMs }) else { return }
                NotificationCenter.default.post(name: .mobileB2PushThread, object: first.id)
            } catch {
                MobileThreadPRLinks.alert("Couldn't read the requests", Self.words(error as? ShortcutFailure ?? .unreachable))
            }
        case .status: MobileScreens.push(.environments)
        case .mac(let id): switchMac(id, store: store)
        case .dictation(let action): _ = FondationDictationBridge.handler?(action)
        }
    }

    private static func words(_ f: ShortcutFailure) -> String { String(localized: f.localizedStringResource) }

    private func switchMac(_ id: String, store: FondationStoreViewModel) {
        guard let mac = MobileEnvironmentStore.shared.saved.first(where: { $0.id == id }), mac.url != store.baseURL.absoluteString,
              let url = URL(string: mac.url) else { return }
        store.reconnect(to: url)
    }

    /// One take at a time. A press while one records shows its draft instead of stopping it or losing words.
    private func showRunningTake() -> Bool {
        let d = MobileDictation.shared
        guard d.recording || d.session.isPaused else { return false }
        if let key = MSGlobalVoice.shared.ownerKey { MSDictationLaunch.openDraft(key) }
        return true
    }

    /// Why the dictation asked for does not start, nil when it can.
    nonisolated static func dictationProblem(available: Bool, idle: Bool) -> ShortcutFailure? {
        if !available { return .dictationOff }
        return idle ? nil : .dictationBusy
    }

    /// Shows a fresh new chat and returns the project its draft belongs to.
    private func openDraft(_ projectId: String?) -> String? {
        let project = projectId ?? MobileNewChat.projectId
        if UIDevice.current.userInterfaceIdiom == .pad {
            NotificationCenter.default.post(name: .mobileScreensProjectAdded, object: project)
        } else {
            // The iPhone's new chat is the root of the Chats tab; `compose` reads its project here.
            let filter = MobileNewChat.filterProjectId
            MobileNewChat.filterProjectId = project
            NotificationCenter.default.post(name: Notification.Name("fondation.command"), object: "compose")
            MobileNewChat.filterProjectId = filter
        }
        return project
    }

    /// Gives the text and the dictation to the composer that just opened. It must hold the store first:
    /// before that, the words would go to the chat that was on screen.
    private func handOver(_ text: String?, dictate: Bool, threadId: String?, projectId: String?, store: FondationStoreViewModel) async {
        guard text != nil || dictate else { return }
        try? await Task.sleep(for: .milliseconds(700)) // the push or pop, and the new composer
        await waitUntil(4) { store.selectedThreadId == threadId }
        guard !Task.isCancelled, store.selectedThreadId == threadId else { return }
        if let text { MobileComposerInbox.deliver(text, threadId: threadId, projectId: projectId, action: nil) }
        guard dictate else { return }
        // The last take may still be writing its text: the chat is open meanwhile.
        let available = MSGlobalVoice.isAvailable, session = MobileDictation.shared.session
        if available { await waitUntil(20) { session.phase == .idle } }
        guard !Task.isCancelled, store.selectedThreadId == threadId else { return }
        if let problem = Self.dictationProblem(available: available, idle: session.phase == .idle) {
            return MobileThreadPRLinks.alert("Couldn't start dictation", Self.words(problem))
        }
        MobileComposerInbox.deliver("", threadId: threadId, projectId: projectId, action: .dictate)
        MobileKeyboard.dismiss() // the voice bar, not the keyboard
        try? await Task.sleep(for: .seconds(1))
        // No composer took it (an unknown chat, a sheet over it): it must not start a microphone later.
        _ = MobileComposerInbox.takeAction(threadId: threadId, projectId: projectId)
    }

    private func waitUntil(_ seconds: TimeInterval, _ ready: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !ready(), Date() < deadline, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(80)) }
    }
}

/// Runs the waiting action once the root screen is up and in front, sends the messages a shortcut left
/// in the outboxes, and keeps the list Shortcuts reads offline.
struct MobileShortcutsRunner: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var ready = false
    private let outbox = MobileThreadOutbox.shared
    private let tasks = MobilePendingTasks.shared

    func body(content: Content) -> some View {
        content
            .task {
                MobileShortcutHost.shared.attach(store)
                // A chat the Mac did not create before the app quit is still in the list, with its message (#16).
                for m in outbox.messages where m.waitsForChat { store.beginThread(for: m, select: false) }
                // Same wait as an icon menu action chosen on a cold launch: the stack is ready.
                try? await Task.sleep(for: .milliseconds(800))
                ready = true
                run()
            }
            .onReceive(NotificationCenter.default.publisher(for: PendingShortcutStore.changed).receive(on: RunLoop.main)) { _ in run() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { run() }
                if phase == .background { publish() }
            }
            .task(id: "\(store.isConnected)|\(outbox.hasQueued)|\(tasks.tasks.count { $0.kind == .queued })") { await flush() }
            .task(id: store.isConnected) {
                guard store.isConnected else { return }
                try? await Task.sleep(for: .seconds(2)) // after the first screen
                if !Task.isCancelled { publish() }
            }
    }

    private func run() {
        guard ready, scenePhase == .active else { return }
        MobileShortcutHost.shared.runPending(store)
    }

    private func publish() {
        guard let shell = store.shell, store.isConnected else { return }
        let old = ShortcutDirectory.saved(for: store.baseURL)
        let new = ShortcutDirectory(base: store.baseURL, shell: shell, providers: store.providers)
        new.save()
        // Siri learns the chat names it can hear in "Open <chat>".
        if old?.chats.map(\.title) != new.chats.map(\.title) { MobileShortcuts.updateAppShortcutParameters() }
    }

    /// Only what belongs to the Mac in use: a chat of another Mac keeps its message.
    private func flush() async {
        while store.isConnected, let shell = store.shell, !Task.isCancelled {
            // A settled chat is not in the shell: its message says which Mac it is for.
            let here = outbox.messages.filter { $0.environment == shell.environment.environmentId }.map(\.threadId)
            let chats = Set(shell.activeThreads.map(\.id)).union(here), projects = Set(shell.projects.map(\.id))
            await outbox.flush(host: store, only: chats)
            var again = outbox.messages.contains { $0.sendState == .queued && chats.contains($0.threadId) }
            let queued = tasks.tasks.filter { $0.kind == .queued }
            if !queued.isEmpty, queued.allSatisfy({ $0.projectId.map(projects.contains) ?? true }) {
                if await tasks.flush(store: store) { again = true }
            }
            guard again else { return }
            try? await Task.sleep(for: .seconds(MobileThreadOutbox.retryEvery))
        }
    }
}
