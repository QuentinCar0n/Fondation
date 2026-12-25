import FondationSpeech
import Foundation
import Observation
import SwiftUI

// Outbox of the messages a person sends (#16), the same on the iPhone, the iPad and the Mac.
//
// A message is written here, on this device, before any network call, with ids made on the device: its run
// id, its idempotency key, and for the first message of a new chat the id of that chat. Only then does the
// composer empty. The message leaves this list when the Mac has taken it. Every try uses the same ids and
// the same route, so a send whose answer was lost, or cut by a kill, runs once.
//
// One runner per chat sends in the order of typing. States (MessageSendState): "Sending…" after 0.6 s,
// "Will send when connected" while there is no answer, "Not sent · Tap to retry" when the host failed or
// refused to create the chat. A message refused for good gives its text back to the composer (`rejected`).

public struct OutboxMessage: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let threadId: String
    public var text: String
    public let createdAtMs: Int64
    public var provider: String?
    public var model: String?
    public var runtimeMode: String?
    /// Same run id and idempotency key on every try: the daemon runs the message once even when
    /// a send went through but its answer was lost (command receipts in fondation-store).
    public var runId: String?
    public var idempotencyKey: String?
    /// nil in entries saved before send states: queued.
    public var state: MessageSendState?
    /// Why the last try failed, for VoiceOver and the bubble's menu.
    public var failure: String?
    public var attachments: [AssetRef]?
    public var effort: String?
    public var thinking: Bool?
    public var fastMode: Bool?
    public var agent: String?
    public var selects: [String: String]?
    public var interactionMode: String?
    /// Queue or Steer asked for a message typed during a turn (#11): `auto`, `queue`, `steer`, `opposite`.
    public var followUp: String?
    /// How it goes out, chosen at the first try and kept: a turn that went through and lost its answer must
    /// not come back as a follow-up of itself.
    public var route: MessageRoute?
    /// First message of a new chat: the chat to create first.
    public var create: Create?
    /// Environment it was written for: never sent to another Mac.
    public var environment: String?
    /// The drafts whose words and files it took. One still on the disk at the next launch is dropped.
    public var draftIds: [String]?
    /// The dictations whose words it holds: on the disk in the same write as the words. The list of `DictationDraftTakes` is
    /// written after, and a kill can come between the two.
    var takes: [UUID]?

    /// The chat a first message creates.
    public struct Create: Codable, Equatable, Sendable {
        public var projectId: String
        public var title: String
        public var provider: String
        public var model: String?
        public var key: String
        public var useWorktree: Bool
        public var baseBranch: String?
        /// The host has it: only the message is left to send.
        public var done = false
        /// What the app does around the creation (`MessageOutbox.beforeCreate`, `afterCreate`).
        public var extras: [String: String]?

        public init(projectId: String, title: String, provider: String, model: String? = nil, useWorktree: Bool = false,
                    baseBranch: String? = nil, extras: [String: String]? = nil) {
            self.projectId = projectId; self.title = title; self.provider = provider; self.model = model
            self.key = MessageOutbox.newIdempotencyKey(); self.useWorktree = useWorktree; self.baseBranch = baseBranch
            self.extras = extras
        }
    }

    public init(threadId: String, text: String, attachments: [AssetRef] = [], provider: String? = nil, model: String? = nil,
                runtimeMode: String? = nil, runId: String? = nil, idempotencyKey: String? = nil) {
        id = "msg_\(UUID().uuidString.prefix(12))"
        self.threadId = threadId
        self.text = text
        createdAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        self.provider = provider; self.model = model; self.runtimeMode = runtimeMode
        self.runId = runId ?? MessageOutbox.newRunId()
        self.idempotencyKey = idempotencyKey ?? MessageOutbox.newIdempotencyKey()
        self.attachments = attachments.isEmpty ? nil : attachments
    }

    public var sendState: MessageSendState { state ?? .queued }
    /// The chat of this message is not on the host yet.
    public var waitsForChat: Bool { create.map { !$0.done } ?? false }
    /// Key of the dictations whose words are in this message (DictationDraftTakes).
    var takesKey: String { DictationDraftTakes.message(runId ?? id) }
}

public enum MessageRoute: Codable, Equatable, Sendable {
    case turn
    /// During a turn: the host queues it or steers with it (#11).
    case followUp(String)
    /// While an approval waits: what the agent should do instead. The host declines the request with it.
    case decline
}

public struct OutboxReply: Equatable, Sendable {
    /// HTTP status, 0 without an answer.
    public var status: Int
    public var failure: String?
    /// The chat has a turn: this message did not start one, and nothing of it was kept.
    public var busy = false
    public init(status: Int, failure: String? = nil, busy: Bool = false) { self.status = status; self.failure = failure; self.busy = busy }
}

/// Text of a message the host refused for good: it returns to the composer of its chat.
public struct RejectedMessage: Codable, Equatable, Sendable {
    public var text: String
    public var reason: String
    public var attachments: [AssetRef] = []
    /// Dictations held by the message (`DictationDraftTakes`), given back to the draft with the text.
    var takesKeys: [String] = []
    /// The same dictations, by key: on the disk in the same write as the text.
    var takes: [String: [UUID]]?
    public init(text: String, reason: String, attachments: [AssetRef] = []) {
        self.text = text; self.reason = reason; self.attachments = attachments
    }
}

/// What the outbox needs from the app's store.
@MainActor
public protocol OutboxHost: AnyObject {
    var isConnected: Bool { get }
    var outboxEnvironment: String? { get }
    func outboxRoute(_ m: OutboxMessage) -> MessageRoute
    func outboxCreate(_ m: OutboxMessage) async -> OutboxReply
    func outboxSend(_ m: OutboxMessage) async -> OutboxReply
}

@MainActor @Observable
public final class MessageOutbox {
    #if os(macOS)
    nonisolated static let sharedKey = "fondation.threadOutbox"
    #else
    nonisolated static let sharedKey = "fondation.mobile.threadOutbox"
    #endif
    public static let shared = MessageOutbox(storeKey: sharedKey, takes: .shared, drafts: .shared)

    public private(set) var messages: [OutboxMessage] = []
    /// Messages on their way right now, since when: "Sending…" shows after `MessageSendState.sendingLabelDelay`.
    public private(set) var sendingSince: [String: Date] = [:]
    public private(set) var rejected: [String: RejectedMessage] = [:]
    /// Steps of the app around the creation of a chat, run again with it after a kill.
    @ObservationIgnored public var beforeCreate: ((OutboxMessage) async -> Void)?
    @ObservationIgnored public var afterCreate: ((OutboxMessage) async -> Void)?
    /// Once per message, before its first try (compaction asked by the person...). Not kept after a kill.
    @ObservationIgnored private var prepare: [String: @MainActor () async -> Void] = [:]
    /// Errors the host answered in a row, per waiting message.
    @ObservationIgnored private var hostErrors: [String: Int] = [:]
    @ObservationIgnored private var runs: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let storeKey: String
    @ObservationIgnored private let disk: DeviceStore
    @ObservationIgnored private let takes: DictationDraftTakes?
    /// The artifact of a draft leaves with its message, and comes back with it (#31).
    @ObservationIgnored private let links: ArtifactDraftLinks?
    @ObservationIgnored private let drafts: ComposerDraftStore?
    /// Drafts of the messages found on the disk at launch, for an app that keeps drafts of its own (new chats on iPhone).
    @ObservationIgnored public let draftIdsAtLaunch: Set<String>

    public init(storeKey: String, disk: DeviceStore = DeviceStore(), takes: DictationDraftTakes? = nil, links: ArtifactDraftLinks? = nil,
                drafts: ComposerDraftStore? = nil) {
        self.storeKey = storeKey
        self.disk = disk
        self.takes = takes
        self.links = links ?? drafts?.artifacts
        self.drafts = drafts
        draftIdsAtLaunch = Self.draftIds(disk, storeKey)
        if let list = disk.read(storeKey, as: [OutboxMessage].self) {
            // A send cut by the app quitting: queued again, with the same ids.
            messages = list.map { m in
                var m = m
                if m.sendState == .sending { m.state = .queued }
                return m
            }
        }
        rejected = disk.read(storeKey + ".rejected") ?? [:]
        // Killed just after Send: a dictation of these words is with them, not with the draft that ended.
        for m in messages { takes?.belong(m.takes ?? [], to: m.takesKey) }
        for (key, ids) in rejected.values.flatMap({ $0.takes ?? [:] }) { takes?.belong(ids, to: key) }
        for (key, id) in drafts?.left ?? [:] { // killed between the message and the end of its draft
            if let m = messages.first(where: { $0.draftIds?.contains(id) == true }) { takes?.move(from: key, to: m.takesKey) }
        }
    }

    nonisolated static func draftIds(_ disk: DeviceStore, _ storeKey: String) -> Set<String> {
        Set((disk.read(storeKey, as: [OutboxMessage].self) ?? []).flatMap { $0.draftIds ?? [] })
    }

    public nonisolated static func newRunId() -> String { "run_\(UUID().uuidString.prefix(8).lowercased())" }
    public nonisolated static func newIdempotencyKey() -> String { "k_\(UUID().uuidString)" }
    public nonisolated static func newThreadId() -> String { "thr_\(UUID().uuidString.prefix(8).lowercased())" }

    // MARK: Read

    public func messages(for threadId: String) -> [OutboxMessage] { messages.filter { $0.threadId == threadId } }
    public func has(_ threadId: String) -> Bool { messages.contains { $0.threadId == threadId } }
    /// True while a message waits for the connection (the app keeps trying then).
    public var hasQueued: Bool { messages.contains { $0.sendState == .queued } }
    public func isSending(_ id: String) -> Bool { sendingSince[id] != nil }
    /// The chat holds text that did not leave: a message that waits or failed, or one the host refused.
    public func holdsUnsent(_ threadId: String) -> Bool {
        rejected[threadId] != nil || messages.contains { $0.threadId == threadId && $0.sendState != .sending }
    }

    // MARK: Write

    /// Writes the message on this device, then the end of its draft, in that order: killed before, the words are in the draft;
    /// killed between the two, the next launch drops the draft (`draftIds`); after, only the message is left. The caller
    /// empties its composer right after, then calls `run`: nothing goes to the host before the draft is over.
    /// `draftKey`: the draft it comes from, whose dictations now belong to the message.
    public func add(_ message: OutboxMessage, from draftKey: String? = nil, connected: Bool = true,
                    prepare step: (@MainActor () async -> Void)? = nil) {
        var m = message
        m.state = connected ? .sending : .queued
        if let draftKey, let links {
            m.text = links.message(m.text, for: draftKey)
        }
        if let draftKey, let id = drafts?.draft(draftKey)?.id { m.draftIds = (m.draftIds ?? []) + [id] }
        if let draftKey { m.takes = takes?.held[draftKey] }
        messages.append(m)
        persist()
        if let draftKey {
            links?.set(nil, for: draftKey)
            drafts?.save(draftKey, .init(text: ""))
        }
        if connected { sendingSince[m.id] = Date() }
        if let step { prepare[m.id] = step }
        if let draftKey { takes?.move(from: draftKey, to: m.takesKey) }
    }

    /// A message for later: it leaves with the next `flush`. Without `runtimeMode` the chat keeps its mode.
    public func enqueue(threadId: String, text: String, provider: String?, model: String?, runtimeMode: String? = nil) {
        add(OutboxMessage(threadId: threadId, text: text, provider: provider, model: model, runtimeMode: runtimeMode), connected: false)
    }

    /// "Edit" and "Delete": the message leaves the outbox. With `draftKey` (Edit) its dictations go back to
    /// that draft with the text; without it they are thrown away with the message. Use the text of the
    /// result: the artifact of the message is a chip of that draft now.
    @discardableResult
    public func take(_ id: String, into draftKey: String? = nil) -> OutboxMessage? {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return nil }
        var m = messages.remove(at: i)
        sendingSince[id] = nil; prepare[id] = nil
        persist()
        if let draftKey { takes?.move(from: m.takesKey, to: draftKey) } else { takes?.confirm(m.takesKey) }
        if let draftKey, let links { m.text = links.take(m.text, for: draftKey) }
        if draftKey != nil { drafts?.comesBack = true }
        return m
    }

    /// The composer of `threadId` takes the text of a refused message back, once.
    public func takeRejected(_ threadId: String, into draftKey: String? = nil) -> RejectedMessage? {
        guard var r = rejected.removeValue(forKey: threadId) else { return nil }
        persistRejected()
        if let draftKey { for k in r.takesKeys { takes?.move(from: k, to: draftKey) } }
        if let draftKey, let links { r.text = links.take(r.text, for: draftKey) }
        if draftKey != nil { drafts?.comesBack = true }
        return r
    }

    /// Two refusals before the composer took the first one back: both texts stay.
    public func reject(_ threadId: String, _ message: RejectedMessage) {
        var m = message
        if let old = rejected[threadId], old.text != m.text {
            m.text = [old.text, m.text].filter { !$0.isEmpty }.joined(separator: "\n\n")
            m.attachments = old.attachments + m.attachments.filter { !old.attachments.contains($0) }
            m.takesKeys = old.takesKeys + m.takesKeys
            m.takes = (old.takes ?? [:]).merging(m.takes ?? [:]) { $1 }
        }
        rejected[threadId] = m
        persistRejected()
    }

    // MARK: Send

    /// Sends what waits in `threadId`, in order. Returns once the chat has nothing left to try now.
    public func run(_ threadId: String, host: any OutboxHost) async {
        if let r = runs[threadId] { await r.value; return } // it reads the list again after each message
        let t = Task { @MainActor in
            await sendAll(threadId, host: host)
            runs[threadId] = nil
        }
        runs[threadId] = t
        await t.value
    }

    /// "Retry" on a failed message: same ids, same options and files.
    public func retry(_ id: String, host: any OutboxHost) async {
        guard let m = messages.first(where: { $0.id == id }), m.sendState == .failed else { return }
        update(id) { $0.state = host.isConnected ? .sending : .queued; $0.failure = nil }
        await run(m.threadId, host: host)
    }

    /// Sends everything that waits, each chat on its own. `only`: these chats, for a caller that knows which
    /// ones are on this Mac.
    public func flush(host: any OutboxHost, only chats: Set<String>? = nil) async {
        guard host.isConnected, !Self.held else { return }
        var waiting: [String] = []
        for m in messages where m.sendState != .failed && chats?.contains(m.threadId) != false && !waiting.contains(m.threadId) {
            waiting.append(m.threadId)
        }
        let sends = waiting.map { id in Task { await run(id, host: host) } }
        for s in sends { await s.value }
    }

    /// Seconds between two tries while messages wait (D10).
    public static let retryEvery: Double = 5

    /// Flushes now, then every `retryEvery` s while messages wait. The app keeps it running, whatever screen
    /// is open.
    public func keepFlushing(host: any OutboxHost) async {
        while !Task.isCancelled {
            await flush(host: host)
            if !hasQueued { return }
            try? await Task.sleep(for: .seconds(Self.retryEvery))
        }
    }

    private func sendAll(_ threadId: String, host: any OutboxHost) async {
        // The message that left just before in this pass: its turn runs, and the saved lists do not say so yet.
        var before: OutboxMessage?
        while host.isConnected, !Self.held, let m = next(threadId, host) {
            let step = await deliver(m, after: before, host: host)
            if step == .wait { break }
            if step == .sent { before = m }
        }
        // No connection: what was about to leave waits, and says so.
        for m in messages where m.threadId == threadId && m.sendState == .sending {
            sendingSince[m.id] = nil
            update(m.id) { $0.state = .queued }
        }
    }

    private func next(_ threadId: String, _ host: any OutboxHost) -> OutboxMessage? {
        // The chat was refused: nothing can go to it until its first message is tried again.
        if messages.contains(where: { $0.threadId == threadId && $0.waitsForChat && $0.sendState == .failed }) { return nil }
        return messages.first { m in
            m.threadId == threadId && m.sendState != .failed
                && (m.environment == nil || host.outboxEnvironment == nil || m.environment == host.outboxEnvironment)
        }
    }

    /// `wait`: the chat has to wait, there was no answer or its creation failed. `gone`: refused, or taken back.
    private enum Step { case sent, gone, wait }

    private func deliver(_ message: OutboxMessage, after before: OutboxMessage?, host: any OutboxHost) async -> Step {
        let id = message.id
        let waited = message.sendState == .queued
        if sendingSince[id] == nil { sendingSince[id] = Date() }
        defer { sendingSince[id] = nil }
        if let step = prepare.removeValue(forKey: id) { await step() }
        guard var m = messages.first(where: { $0.id == id }) else { return .gone } // taken back meanwhile
        if m.waitsForChat {
            await beforeCreate?(m)
            let reply = await host.outboxCreate(m)
            switch OutboxSendOutcome.of(status: reply.status) {
            case .sent: break
            case .retryLater:
                keep(id, reply, waited: waited)
                return .wait
            case .refused:
                fail(id, reply)
                return .wait
            }
            m.create?.done = true
            update(id) { $0.create?.done = true }
            await afterCreate?(m)
        }
        guard messages.contains(where: { $0.id == id }) else { return .gone }
        if m.route == nil {
            m.route = host.outboxRoute(m)
            // A message for another provider stays a turn: the daemon holds it with its provider.
            if m.route == .turn, let before, before.provider == m.provider { m.route = .followUp(m.followUp ?? "auto") }
            let route = m.route
            update(id) { $0.route = route } // on disk before the call: a retry takes the same way
        }
        var reply = await host.outboxSend(m)
        if reply.busy, m.route == .turn {
            // Another device, or an old list: a turn runs or waits for an answer there. The message goes behind it.
            m.route = .followUp(m.followUp ?? "auto")
            let route = m.route
            update(id) { $0.route = route }
            reply = await host.outboxSend(m)
        }
        switch OutboxSendOutcome.of(status: reply.status) {
        case .sent:
            // The audio first: killed between the two, the message leaves again with its key and runs once. In the other
            // order its words would be offered again.
            takes?.confirm(m.takesKey)
            remove(id)
            return .sent
        case .refused:
            // Its words are with the composer before they leave the outbox: a kill between the two loses nothing.
            var r = RejectedMessage(text: m.text, reason: reply.failure ?? "An error occurred.", attachments: m.attachments ?? [])
            r.takesKeys = [m.takesKey]
            r.takes = m.takes.map { [m.takesKey: $0] }
            reject(m.threadId, r)
            remove(id)
            return .gone
        case .retryLater:
            keep(id, reply, waited: waited)
            return .wait
        }
    }

    /// Errors in a row from a host that answers, before a waiting message says "Not sent" with the reason.
    static let errorsBeforeFailure = 3

    /// The message was not taken this time. No answer, or a host that restarts (503): it waits. An error on a
    /// message just sent: it says so, with Retry. A message that already waited goes on a few times first.
    private func keep(_ id: String, _ reply: OutboxReply, waited: Bool) {
        if reply.status == 0 || reply.status == 503 {
            hostErrors[id] = nil
        } else {
            hostErrors[id, default: 0] += 1
            if !waited || hostErrors[id]! >= Self.errorsBeforeFailure { fail(id, reply); return }
        }
        update(id) { $0.state = .queued }
    }

    private func fail(_ id: String, _ reply: OutboxReply) {
        hostErrors[id] = nil
        update(id) { $0.state = .failed; $0.failure = reply.failure }
        #if os(iOS)
        if messages.contains(where: { $0.id == id }) { Haptics.play(.failure) }
        #endif
    }

    private func remove(_ id: String) {
        hostErrors[id] = nil
        withAnimation(.easeOut(duration: 0.18)) { messages.removeAll { $0.id == id } }
        persist()
    }

    private func update(_ id: String, _ change: (inout OutboxMessage) -> Void) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        withAnimation(.easeOut(duration: 0.18)) { change(&messages[i]) }
        persist()
    }

    private func persist() { disk.write(storeKey, messages) }
    private func persistRejected() { disk.write(storeKey + ".rejected", rejected) }

    /// Test hook (DEBUG): FONDATION_TEST_OUTBOX_HOLD=1 keeps the outbox from sending.
    private static var held: Bool {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "FONDATION_TEST_OUTBOX_HOLD") == "1"
        #else
        return false
        #endif
    }
}
