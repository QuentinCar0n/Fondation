import FondationKit
import SwiftUI

// [ios-screens] iOS ComposerAttachmentStrip.tsx : pièce jointe en cours d'envoi dans la bande du composer.
// Pastille "↑ <n>%" (libellé "Uploading <nom>, <n>%"), échec = bord rouge + "↻ Retry" (libellé
// "Retry uploading <nom>", indice = cause), et "Preparing pasted image" pendant qu'une image collée
// est lue. Une fois envoyée, la pièce jointe rejoint les puces "Open <nom>" / "Remove <nom>".

@MainActor @Observable
final class MobileScreensUploadQueue {
    struct Item: Identifiable, Equatable {
        let id = UUID()
        let filename: String
        let mime: String
        let data: Data
        var progress: Double = 0
        var failed: String?
        /// The daemon has the file; an item picked before it is still on its way (see `settle`).
        var ref: AssetRef?
        static func == (a: Item, b: Item) -> Bool { a.id == b.id && a.progress == b.progress && a.failed == b.failed && a.ref == b.ref }
    }

    private(set) var items: [Item] = []
    /// Images collées en cours de lecture.
    var preparing = 0

    /// Lance l'envoi ; `onDone` reçoit la référence quand le démon l'a acceptée.
    func start(store: FondationStoreViewModel, filename: String, mime: String, data: Data,
               onDone: @escaping @MainActor (AssetRef) -> Void) {
        run(store: store, id: add(filename: filename, mime: mime, data: data), onDone: onDone)
    }

    func add(filename: String, mime: String, data: Data) -> UUID {
        let item = Item(filename: filename, mime: mime, data: data)
        items.append(item)
        return item.id
    }

    /// Hands the files over in the order they were picked: two uploads that ended the other way round
    /// swapped their thumbnails (issue #25). A failed one holds nobody back.
    private func settle() {
        while let i = items.firstIndex(where: { $0.failed == nil }), let ref = items[i].ref {
            let id = items.remove(at: i).id
            done.removeValue(forKey: id)?(ref)
        }
    }

    func finish(_ id: UUID, ref: AssetRef, onDone: @escaping @MainActor (AssetRef) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].ref = ref
        done[id] = onDone
        settle()
    }

    private var done: [UUID: @MainActor (AssetRef) -> Void] = [:]

    func retry(store: FondationStoreViewModel, id: UUID, onDone: @escaping @MainActor (AssetRef) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].failed = nil
        items[i].progress = 0
        run(store: store, id: id, onDone: onDone)
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        done[id] = nil
        settle()
    }

    private func run(store: FondationStoreViewModel, id: UUID, onDone: @escaping @MainActor (AssetRef) -> Void) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let failNext = UserDefaults.standard.string(forKey: "FONDATION_UPLOAD_FAIL") == "1" && item.progress == 0 && !retried.contains(id)
        let slow = UserDefaults.standard.string(forKey: "FONDATION_UPLOAD_SLOW") == "1"
        Task { @MainActor in
            if slow { // test : laisse voir la pastille de progression
                for p in [0.12, 0.37, 0.64] { set(id, progress: p); try? await Task.sleep(for: .seconds(1.5)) }
            }
            if failNext {
                retried.insert(id)
                try? await Task.sleep(for: .seconds(0.6))
                fail(id, "The upload failed. Check the connection and try again.")
                return
            }
            let ref = await store.uploadAttachment(filename: item.filename, mime: item.mime, data: item.data) { p in
                Task { @MainActor in self.set(id, progress: max(p, slow ? 0.64 : 0)) }
            }
            if let ref {
                // Retirée pendant l'envoi : la pièce n'entre pas dans le brouillon.
                guard items.contains(where: { $0.id == id }) else { return }
                MobileAttachmentMedia.shared.promote(upload: id, ref: ref, data: item.data)
                finish(id, ref: ref, onDone: onDone)
            } else {
                fail(id, "The upload failed. Check the connection and try again.")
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
        settle()
    }

    static func percent(_ p: Double) -> Int { Int((min(max(p, 0), 1) * 100).rounded(.down)) }
}

/// Puces des envois en cours, placées devant les pièces jointes prêtes.
struct MobileScreensUploadChips: View {
    let queue: MobileScreensUploadQueue
    let onRetry: (UUID) -> Void

    var body: some View {
        ForEach(queue.items) { item in
            HStack(spacing: 4) {
                Text(item.filename).textFont(12).lineLimit(1).foregroundStyle(MStyle.fg)
                Button { if item.failed != nil { onRetry(item.id) } } label: {
                    HStack(spacing: 2) {
                        Image(systemName: item.failed != nil ? "arrow.clockwise" : "arrow.up").glyphFont(9, weight: .bold)
                        Text(item.failed != nil ? "Retry" : "\(MobileScreensUploadQueue.percent(item.progress))%").textFont(10)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Color.black.opacity(0.7), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(item.failed == nil)
                .accessibilityLabel(item.failed != nil ? "Retry uploading \(item.filename)"
                                    : "Uploading \(item.filename), \(MobileScreensUploadQueue.percent(item.progress))%")
                .accessibilityHint(item.failed ?? "")
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 24)
            .background(MStyle.chip, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(item.failed != nil ? MStyle.danger : .clear, lineWidth: 2))
        }
        ForEach(0..<queue.preparing, id: \.self) { _ in
            ProgressView().controlSize(.mini)
                .frame(width: 24, height: 24)
                .background(MStyle.chip, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityElement()
                .accessibilityLabel("Preparing pasted image")
        }
    }
}
