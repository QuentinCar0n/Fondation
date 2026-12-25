import Foundation
import Observation
import SwiftUI

/// Files of the composer on their way to the daemon (#25). Each one keeps the draft it was added to: the
/// composer shows only its own, and a file joins its draft whatever chat is on screen when its upload ends.
@MainActor @Observable
public final class DraftUploadQueue {
    public struct Entry: Identifiable, Equatable, Sendable {
        public let id = UUID()
        public let url: URL
        /// Its draft: a key of `ComposerDraftStore`.
        public fileprivate(set) var draft: String
        public fileprivate(set) var failed: Bool
        /// Part sent, from 0 to 1.
        public fileprivate(set) var progress: Double = 0
        /// The daemon has the file, the others of the same pick are still on their way: they join together.
        public fileprivate(set) var ref: AssetRef?

        public init(url: URL, draft: String, failed: Bool = false) {
            self.url = url
            self.draft = draft
            self.failed = failed
        }
    }

    /// Uploads one file. Nil: it failed.
    public typealias Send = @MainActor (Entry) async -> AssetRef?
    /// Gives files to the draft of this key.
    public typealias Join = @MainActor ([AssetRef], String) -> Void

    public private(set) var entries: [Entry]

    public init(entries: [Entry] = []) { self.entries = entries }

    public func files(of draft: String) -> [Entry] { entries.filter { $0.draft == draft } }

    /// The files of this draft still on their way. A failed one keeps its Retry, no message waits for it.
    public func waiting(for draft: String) -> [Entry] { entries.filter { $0.draft == draft && !$0.failed } }

    /// What a message of this draft waits for, taken when it is sent. A file that had failed by then holds
    /// nothing back. One that fails later ends the wait, and the message stays in the composer: it never leaves
    /// without a file the person saw going with it.
    public func wait(for draft: String) -> Wait {
        Wait(queue: self, draft: draft, failed: Set(entries.filter(\.failed).map(\.id)))
    }

    @MainActor
    public struct Wait {
        fileprivate let queue: DraftUploadQueue
        fileprivate let draft: String
        /// Failed before the message was sent.
        fileprivate let failed: Set<UUID>

        public var holds: Bool { !lost && !queue.waiting(for: draft).isEmpty }
        /// A file failed since: the person sends again without it, or presses Retry.
        public var lost: Bool { queue.files(of: draft).contains { $0.failed && !failed.contains($0.id) } }
    }

    /// Files picked together show together, go one by one, and join their draft together.
    public func add(_ urls: [URL], to draft: String, send: Send, join: Join) async {
        guard !urls.isEmpty else { return }
        let picked = urls.map { Entry(url: $0, draft: draft) }
        // An animated change, not an animated view: the composer around the row grows with it.
        withAnimation(FMotion.spring) { entries.append(contentsOf: picked) }
        for file in picked { await upload(file.id, send) }
        settle(picked.map(\.id), join)
    }

    /// Sends a failed file again.
    public func retry(_ id: UUID, send: Send, join: Join) async {
        guard let i = index(id), entries[i].failed else { return }
        entries[i].failed = false
        entries[i].progress = 0
        await upload(id, send)
        settle([id], join)
    }

    public func remove(_ id: UUID) { entries.removeAll { $0.id == id } }

    /// The draft is thrown away, its files with it.
    public func removeAll(of draft: String) { entries.removeAll { $0.draft == draft } }

    /// The draft became a chat: what did not leave with its first message goes there too.
    public func move(from draft: String, to other: String) {
        for i in entries.indices where entries[i].draft == draft { entries[i].draft = other }
    }

    public func setProgress(_ id: UUID, _ progress: Double) {
        guard let i = index(id), !entries[i].failed else { return }
        entries[i].progress = min(max(progress, entries[i].progress), 1)
    }

    private func index(_ id: UUID) -> Int? { entries.firstIndex { $0.id == id } }

    private func upload(_ id: UUID, _ send: Send) async {
        guard let i = index(id) else { return } // removed before its turn
        let ref = await send(entries[i])
        guard let j = index(id) else { return } // removed on its way
        if let ref { entries[j].ref = ref } else { entries[j].failed = true }
    }

    /// The files that arrived leave the queue and join their draft in one step: no chip leaves the row.
    private func settle(_ ids: [UUID], _ join: Join) {
        let done = entries.filter { ids.contains($0.id) && $0.ref != nil }
        guard let draft = done.first?.draft else { return }
        entries.removeAll { ids.contains($0.id) && $0.ref != nil }
        join(done.compactMap(\.ref), draft)
    }
}

extension ComposerDraftStore {
    /// Whether the composer shows the draft `key`. Nil while a chat takes the place of another: `open` is the new
    /// chat already, `field` still the draft of the last one, whose text must not go out as the text of `key`.
    public static func shows(_ key: String, open: String, field: String?) -> Bool? {
        (key == open) == (key == field) ? key == open : nil
    }

    /// Adds files to a draft as it is on this device: its text does not change.
    public func attach(_ files: [AssetRef], to key: String, projectId: String? = nil) {
        var d = draft(key) ?? Draft(text: "", projectId: projectId)
        d.attachments = d.attachments.addingFiles(files)
        save(key, d)
    }
}

extension Array where Element == AssetRef {
    /// Each file once: two equal files made two chips that left the row together (#25).
    public func addingFiles(_ files: [AssetRef]) -> [AssetRef] {
        files.reduce(into: self) { all, file in
            if !all.contains(file) { all.append(file) }
        }
    }
}
