import FondationKit
import SwiftUI

// [ios-screens] iOS ComposerAttachmentStrip.tsx : pièces jointes du brouillon d'un fil, celles que le démon a,
// celles qu'on lit et celles qu'on envoie, avec le message qui attend la fin des envois (#25). Échec = bord
// rouge + "Retry uploading <nom>", indice = cause. Puces : MobileAttachmentChipRow.swift ; ligne d'attente :
// MobileUploadWait.swift.

/// The files of one draft. One object per draft, kept outside the view: a chat left and opened again finds its
/// uploads, and one that ended meanwhile is in its draft (#25).
@MainActor @Observable
final class MobileScreensUploadQueue {
    struct Item: Identifiable, Equatable {
        let id = UUID()
        var filename: String
        var mime: String
        var data = Data()
        /// Chosen: its bytes are not here yet.
        var reading = false
        var progress: Double = 0
        var failed: String?
        /// The daemon has the file; an item picked before it is still on its way (see `settle`).
        var ref: AssetRef?
        static func == (a: Item, b: Item) -> Bool {
            a.id == b.id && a.filename == b.filename && a.reading == b.reading && a.progress == b.progress
                && a.failed == b.failed && a.ref == b.ref
        }
    }

    /// A message sent while files were on their way: frozen at the tap, it leaves with the last of them.
    struct Held {
        let id = UUID()
        /// What the field held at the tap, and the quote above it with its comment.
        let words: String
        let quote: [String]
        /// Files only: with none left, there is nothing to send.
        let needsFile: Bool
        let send: @MainActor ([AssetRef]) -> Void
        /// Empties the composer that shows the draft.
        var empty: @MainActor () -> Void
        /// One of its files will not come: what its composer says (see `stay`).
        var lost: String?
    }

    /// MobileVoiceKey of the composer.
    let draft: String
    /// With the daemon, in the order they were picked.
    private(set) var files: [AssetRef]
    /// Being read, on their way or failed.
    private(set) var items: [Item] = []
    @ObservationIgnored private(set) var held: Held?
    /// Quote of the message that left last (see `quoted`).
    @ObservationIgnored private var leftQuote: [String]?
    /// The composer says that the message waits: not before 0.4 s, then for 0.5 s at least (no flash).
    private(set) var showsWait = false
    @ObservationIgnored private var justShown = false
    private let showDelay: Duration
    private let minVisible: Duration
    @ObservationIgnored private let audio: W4RawAudio

    private static var byDraft: [String: MobileScreensUploadQueue] = [:]
    /// The composer on screen: its draft, and which one it is (one rebuilt in place shows before the old one goes).
    private(set) static var shown: (draft: String, composer: UUID)?
    static func gone(_ composer: UUID) { if shown?.composer == composer { shown = nil } }

    static func of(_ draft: String) -> MobileScreensUploadQueue {
        if let known = byDraft[draft] { return known }
        let queue = MobileScreensUploadQueue(draft: draft)
        byDraft[draft] = queue
        return queue
    }

    init(draft: String, showDelay: Duration = .milliseconds(400), minVisible: Duration = .milliseconds(500), audio: W4RawAudio = .shared) {
        self.draft = draft
        self.audio = audio
        self.showDelay = showDelay
        self.minVisible = minVisible
        files = Self.kept(draft)
    }

    // MARK: Files

    /// What the draft keeps on this device (captures: the files they ask for). It can be ahead of `files`: a
    /// message can leave without this queue while no composer shows the draft (a dictation that ends there).
    private static func kept(_ draft: String) -> [AssetRef] {
        let seed = MobileDraftSeed.assets()
        return seed.isEmpty ? unique(ComposerDraftStore.shared.draft(draft)?.attachments ?? []) : seed
    }

    /// The draft holds these files now, one chip per file.
    func keep(_ list: [AssetRef]) {
        files = Self.unique(list)
        var saved = ComposerDraftStore.shared.draft(draft) ?? ComposerDraftStore.Draft(text: "")
        saved.attachments = files
        ComposerDraftStore.shared.save(draft, saved)
    }

    private static func unique(_ list: [AssetRef]) -> [AssetRef] {
        var kept: [AssetRef] = []
        for a in list where !kept.contains(where: { $0.isSameFile(as: a) }) { kept.append(a) }
        return kept
    }

    /// One place per file at once, then each file is read, checked and sent in its turn (#25).
    func attach(_ sources: [MobileIncomingSource], store: FondationStoreViewModel) async {
        let places = sources.map { Item(filename: $0.filename, mime: $0.mime, reading: true) }
        items += places
        var notice: [String] = []
        for (place, source) in zip(places, sources) where holder(place.id) != nil {
            var read: [MobileIncomingFile] = []
            if let file = await source.read() {
                read = await MobileAttachmentIntake.normalize([file])
            } else if MobileAttachmentIntake.readWarnings.isEmpty {
                MobileAttachmentIntake.readWarnings.append(.unreadable(name: source.filename))
            }
            guard let queue = holder(place.id) else { MobileAttachmentIntake.readWarnings = []; continue } // removed while it was read
            let sent = queue.items.filter { !$0.reading }
            let imageBytes = queue.files.filter { $0.mime.hasPrefix("image/") }.reduce(0) { $0 + Int($1.sizeBytes) }
                + sent.filter { $0.mime.hasPrefix("image/") }.reduce(0) { $0 + $1.data.count }
            let r = MobileAttachmentIntake.admit(read, existingCount: queue.files.count + sent.count, existingImageBytes: imageBytes)
            if let message = r.message {
                // The files of one choice share one notice: the next refusal does not wipe the one before.
                for line in message.components(separatedBy: "\n") where !notice.contains(line) { notice.append(line) }
                MobileAttachmentMedia.shared.show(notice: notice.joined(separator: "\n"))
            }
            if let file = r.accepted.first { queue.fill(place.id, with: file, store: store); continue }
            queue.held?.lost = (notice + [String(localized: "Message not sent")]).joined(separator: "\n")
            queue.remove(place.id)
        }
    }

    /// The file of a place is here: it leaves for the daemon.
    private func fill(_ id: UUID, with file: MobileIncomingFile, store: FondationStoreViewModel) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items[i]
        item.filename = file.filename
        item.mime = file.mime
        item.data = file.data
        item.reading = false
        items[i] = item
        run(store: store, id: id)
    }

    /// The queue that has this file now: a new chat takes its files along when its project changes (`move`).
    private func holder(_ id: UUID) -> MobileScreensUploadQueue? {
        ([self] + Self.byDraft.values).first { q in q.items.contains { $0.id == id } }
    }

    func start(store: FondationStoreViewModel, filename: String, mime: String, data: Data) {
        run(store: store, id: add(filename: filename, mime: mime, data: data))
    }

    func add(filename: String, mime: String, data: Data) -> UUID {
        let item = Item(filename: filename, mime: mime, data: data)
        items.append(item)
        return item.id
    }

    /// Hands the files over in the order they were picked: two uploads that ended the other way round
    /// swapped their thumbnails (issue #25). A failed one holds nobody back.
    private func settle() {
        var ready: [AssetRef] = [], names: [String] = []
        while let i = items.firstIndex(where: { $0.failed == nil }), let ref = items[i].ref {
            names.append(items[i].filename)
            items.remove(at: i)
            ready.append(ref)
        }
        if !ready.isEmpty { keep(Self.kept(draft) + ready) }
        for name in names { audio.done(name) } // the draft has it: the file of a recording can go (#18)
        leave()
    }

    func finish(_ id: UUID, ref: AssetRef) {
        // Retirée pendant l'envoi : la pièce n'entre pas dans le brouillon.
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if (Self.kept(draft) + items.compactMap(\.ref)).contains(where: { $0.isSameFile(as: ref) }) {
            audio.done(items[i].filename)
            items.remove(at: i) // added twice: one file for the daemon, so one chip (#25)
        } else {
            MobileAttachmentMedia.shared.promote(upload: id, ref: ref, data: items[i].data)
            items[i].ref = ref
        }
        settle()
    }

    func retry(store: FondationStoreViewModel, id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].failed = nil
        items[i].progress = 0
        run(store: store, id: id)
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        settle()
    }

    func remove(_ asset: AssetRef) {
        for i in items where i.ref == asset { audio.done(i.filename) }
        items.removeAll { $0.ref == asset }
        keep(files.filter { $0 != asset })
        settle()
    }

    private func run(store: FondationStoreViewModel, id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let failNext = UserDefaults.standard.string(forKey: "FONDATION_UPLOAD_FAIL") == "1" && item.progress == 0 && !retried.contains(id)
        let slow = UserDefaults.standard.string(forKey: "FONDATION_UPLOAD_SLOW") == "1"
        Task { @MainActor in
            if slow { // test : laisse voir la pastille de progression
                for p in [0.12, 0.37, 0.64] { holder(id)?.set(id, progress: p); try? await Task.sleep(for: .seconds(1.5)) }
            }
            if failNext {
                retried.insert(id)
                try? await Task.sleep(for: .seconds(0.6))
                holder(id)?.fail(id, "The upload failed. Check the connection and try again.")
                return
            }
            let ref = await store.uploadAttachment(filename: item.filename, mime: item.mime, data: item.data) { p in
                Task { @MainActor in self.holder(id)?.set(id, progress: max(p, slow ? 0.64 : 0)) }
            }
            if let ref {
                holder(id)?.finish(id, ref: ref)
            } else {
                holder(id)?.fail(id, "The upload failed. Check the connection and try again.")
            }
        }
    }

    private var retried: Set<UUID> = []

    private func set(_ id: UUID, progress: Double) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].failed == nil else { return }
        items[i].progress = min(max(progress, items[i].progress), 1)
    }

    func fail(_ id: UUID, _ reason: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].failed = reason
        held?.lost = String(localized: "Message not sent: an upload failed")
        settle()
    }

    /// Its files go to another draft: a new chat changes its project, or its first message opens the chat, where
    /// the files that failed keep their Retry. Answers the words of a message that waited there: it comes back.
    @discardableResult
    func move(to other: MobileScreensUploadQueue) -> String? {
        guard other !== self else { return nil }
        audio.move(from: draft, to: other.draft)
        release()
        let words = other.release()
        other.items += items
        items = []
        if !files.isEmpty {
            other.keep(Self.kept(other.draft) + files)
            keep([])
        }
        return words
    }

    static func percent(_ p: Double) -> Int { Int((min(max(p, 0), 1) * 100).rounded(.down)) }

    // MARK: The message that waits

    /// Files are being read or sent. A failed one is not waited for.
    var busy: Bool { items.contains { $0.failed == nil } }

    /// Sends the message now, or by itself once the files on their way are with the daemon (#25).
    func send(words: String, quote: [String], needsFile: Bool, empty: @escaping @MainActor () -> Void,
              _ send: @escaping @MainActor ([AssetRef]) -> Void) {
        let message = Held(words: words, quote: quote, needsFile: needsFile, send: send, empty: empty)
        guard busy else { go(message); return }
        held = message
        Task { await tell(message.id) }
    }

    private func go(_ message: Held) {
        let sent = files
        files = []
        leftQuote = message.quote
        message.send(sent) // in the outbox first, which ends the draft: never the other way (#16)
        ComposerDraftStore.shared.save(draft, ComposerDraftStore.Draft(text: ""))
        message.empty()
    }

    private func tell(_ id: UUID) async {
        try? await Task.sleep(for: showDelay)
        guard held?.id == id else { return }
        justShown = true
        withAnimation(MobileMotion.fade) { showsWait = true }
        try? await Task.sleep(for: minVisible)
        guard held?.id == id else { return }
        justShown = false
        leave()
    }

    private func leave() {
        guard let message = held, message.lost != nil || !busy, !justShown else { return }
        release()
        if let reason = message.lost { stay(message.id, reason) } else if !message.needsFile || !files.isEmpty { go(message) }
    }

    /// It never leaves without a file the person saw going with it: it stays in its composer, and the app says so
    /// where the person is. Sent again, it goes without that file (#25).
    private func stay(_ message: UUID, _ reason: String) {
        if Self.shown?.draft == draft {
            MobileAttachmentMedia.shared.show(notice: reason)
            AccessibilityNotification.Announcement(reason).post()
        } else {
            NoticeCenter.shared.post(AppNotice(id: "sent-while-uploading:\(message)", kind: .info, title: "Message kept as a draft",
                                               threadId: draft.hasPrefix("draft:") ? nil : draft))
        }
    }

    /// The message goes back to its composer, which still has its words and files. Answers its words.
    @discardableResult
    func release() -> String? {
        guard let message = held else { return nil }
        held = nil
        justShown = false
        withAnimation(MobileMotion.fade) { showsWait = false }
        return message.words
    }

    /// Other words in the field than the ones sent: the person edits, the message no longer leaves by itself.
    func edited(_ words: String) {
        if let held, held.words != words { release() }
    }

    /// The same for the quote. True: it is the one of a message that left while its chat was closed, and the chat
    /// came back with it (MobileQuoteKeeper).
    func quoted(_ quote: [String]) -> Bool {
        if let held, held.quote != quote { release() }
        defer { leftQuote = nil }
        return leftQuote == quote
    }

    /// The composer of this draft is on screen, with the files the draft keeps. A message that waits empties this
    /// composer, not the one it was written in and that is gone.
    func show(in composer: UUID, empty: @escaping @MainActor () -> Void) {
        Self.shown = (draft, composer)
        held?.empty = empty
        let kept = Self.kept(draft)
        if files != kept { files = kept }
    }
}

extension AssetRef {
    /// One chip for both: same content and same name. A picture counts by its content alone, two copies of a
    /// photo look the same.
    func isSameFile(as other: AssetRef) -> Bool {
        hashBlake3 == other.hashBlake3 && (filename == other.filename || mime.hasPrefix("image/"))
    }
}
