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
        let store = ComposerDraftStore()
        store.flushWhenTheAppLeaves()
        return store
    }()
    public static let newThreadKey = "__new_thread__"

    public struct Draft: Codable, Equatable, Sendable {
        public var text: String
        public var attachments: [AssetRef]
        /// Project picked for a new chat.
        public var projectId: String?
        public init(text: String, attachments: [AssetRef] = [], projectId: String? = nil) {
            self.text = text; self.attachments = attachments; self.projectId = projectId
        }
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
    private static let storageKey = "fondation.threadDrafts.v1"

    public init(disk: DeviceStore = DeviceStore(), writeDelay: Duration = .milliseconds(250)) {
        self.disk = disk
        self.writeDelay = writeDelay
        artifacts = ArtifactDraftLinks(disk: disk)
        let saved = disk.read(Self.storageKey, as: [String: Draft].self) ?? [:]
        drafts = saved
        unsent = Set(saved.filter { $0.value.hasContent }.keys)
    }

    public func hasDraft(_ key: String) -> Bool { unsent.contains(key) }
    public func draft(_ key: String) -> Draft? { drafts[key] }

    /// The composer of `key` now holds this. Empty: no draft any more.
    public func save(_ key: String, _ draft: Draft) {
        guard drafts[key] != draft else { return }
        if draft.hasContent {
            drafts[key] = draft
            if !unsent.contains(key) { unsent.insert(key) }
        } else {
            guard drafts.removeValue(forKey: key) != nil else { return }
            unsent.remove(key)
        }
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
