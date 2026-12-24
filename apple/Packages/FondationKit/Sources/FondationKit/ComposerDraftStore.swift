import Foundation
import Observation
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Unsent text and files of every chat, on this device (#16): they survive leaving the chat, the background,
/// a kill and a lost connection. The same store on the iPhone, the iPad and the Mac; its key and format are
/// those the Mac already had, its place is a file (DeviceStore). The new chat of the Mac has its own entry (`newThreadKey`); on the iPhone new
/// chats keep one draft per project (MobilePendingTasks).
///
/// Memory changes at each keystroke, the disk a moment later (`flush` writes at once). A view that only asks
/// which chats hold a draft reads `unsent`, which changes when a draft appears or goes, not while typing.
@MainActor @Observable
public final class ComposerDraftStore {
    public static let shared: ComposerDraftStore = {
        let store = ComposerDraftStore(outboxKey: MessageOutbox.sharedKey)
        store.flushWhenTheAppLeaves()
        return store
    }()
    public static let newThreadKey = "__new_thread__"

    public struct Draft: Codable, Equatable, Sendable {
        public var text: String
        public var attachments: [AssetRef]
        /// Project picked for a new chat.
        public var projectId: String?
        /// The same from its first word until it is empty again. The message it becomes carries it
        /// (`OutboxMessage.draftIds`), so an app killed between the two writes does not show it again.
        var id: String?
        public init(text: String, attachments: [AssetRef] = [], projectId: String? = nil) {
            self.text = text; self.attachments = attachments; self.projectId = projectId
        }
        public static func == (a: Self, b: Self) -> Bool { a.text == b.text && a.attachments == b.attachments && a.projectId == b.projectId }
        public var hasContent: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty }
    }

    public private(set) var drafts: [String: Draft]
    /// Chats with an unsent draft.
    public private(set) var unsent: Set<String>
    /// The artifact each draft asks to change.
    public let artifacts: ArtifactDraftLinks
    @ObservationIgnored private let disk: DeviceStore
    @ObservationIgnored private let writeDelay: Duration
    @ObservationIgnored private(set) var pendingWrite: Task<Void, Never>?
    /// A message gave its words back: they left the outbox, and the composer that takes them is not on the disk yet.
    @ObservationIgnored var comesBack = false
    private static let storageKey = "fondation.threadDrafts.v1"
    /// Drafts found on the disk whose message is in the outbox, by key: dropped, the message has their words.
    @ObservationIgnored let left: [String: String]

    /// `outboxKey`: where the outbox of this app keeps its messages.
    public init(disk: DeviceStore = DeviceStore(), writeDelay: Duration = .milliseconds(250), outboxKey: String? = nil) {
        self.disk = disk
        self.writeDelay = writeDelay
        artifacts = ArtifactDraftLinks(disk: disk)
        var saved = disk.read(Self.storageKey, as: [String: Draft].self) ?? [:]
        let sent = outboxKey.map { MessageOutbox.draftIds(disk, $0) } ?? []
        let left = saved.compactMapValues { d in d.id.flatMap { sent.contains($0) ? $0 : nil } }
        for key in left.keys { saved[key] = nil; artifacts.set(nil, for: key) }
        let unnamed = saved.filter { $0.value.id == nil }.keys // of the version before
        for key in unnamed { saved[key]?.id = Self.newId() }
        self.left = left
        drafts = saved
        unsent = Set(saved.filter { $0.value.hasContent }.keys)
        if !left.isEmpty || !unnamed.isEmpty { disk.write(Self.storageKey, saved) }
    }

    public nonisolated static func newId() -> String { "dft_\(UUID().uuidString.prefix(12))" }

    public func hasDraft(_ key: String) -> Bool { unsent.contains(key) }
    public func draft(_ key: String) -> Draft? { drafts[key] }

    /// The composer of `key` now holds this. Empty: no draft any more, on the disk too. Words that leave as a message are in
    /// the outbox before that (`MessageOutbox.add` ends their draft itself).
    public func save(_ key: String, _ draft: Draft) {
        guard drafts[key] != draft else { return }
        if draft.hasContent {
            var named = draft
            named.id = drafts[key]?.id ?? Self.newId()
            drafts[key] = named
            if !unsent.contains(key) { unsent.insert(key) }
        } else {
            guard drafts.removeValue(forKey: key) != nil else { return }
            unsent.remove(key)
            flush() // at once: after a kill, words sent or thrown away would be in the composer again
            return
        }
        if comesBack { comesBack = false; flush(); return }
        guard pendingWrite == nil else { return }
        let delay = writeDelay
        pendingWrite = Task { [weak self] in
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { self?.flush() }
        }
    }

    /// Changes the text of a draft that is not on screen (a dictation that ends elsewhere).
    public func edit(_ key: String, projectId: String? = nil, _ change: (String) -> String) {
        var d = drafts[key] ?? Draft(text: "", projectId: projectId)
        d.text = change(d.text)
        save(key, d)
    }

    /// The app can be ended without a word once it left the front: the last keystrokes are written first.
    private func flushWhenTheAppLeaves() {
        #if os(macOS)
        let names = [NSApplication.didResignActiveNotification, NSApplication.willTerminateNotification]
        #elseif os(iOS)
        let names = [UIApplication.willResignActiveNotification, UIApplication.willTerminateNotification]
        #else
        let names: [Notification.Name] = []
        #endif
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            }
        }
    }

    /// Writes now: the composer goes away, the app leaves the front, a dictation ends, a message leaves.
    public func flush() {
        pendingWrite?.cancel()
        pendingWrite = nil
        disk.write(Self.storageKey, drafts)
    }
}
