import AppKit
import FondationKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

// Pièces jointes du composer Mac : une seule rangée de puces pour les envois en cours et les pièces prêtes.
// Images en vignettes 64 pt, documents en cartes (icône teintée du type, nom, type et taille), anneau de
// progression pendant l'envoi, coche verte qui s'efface, échec avec Retry, retrait à ressort et reflux de
// la rangée, Quick Look au clic, qui sort de la vignette (QuickLookZoom). Limites partagées avec iOS
// (FondationKit AttachmentLimits), affichées en ligne sous la rangée.

/// Vignettes en mémoire et coches "envoyé" des pièces du brouillon.
@MainActor @Observable
final class MacAttachmentMedia {
    static let shared = MacAttachmentMedia()
    private(set) var thumbs: [String: NSImage] = [:]
    private(set) var localFiles: [String: URL] = [:]
    private(set) var justUploaded: Set<String> = []
    /// Uploaded piece -> key of its upload chip: the same chip stays in the row (#25). By file, not by content:
    /// the same bytes under two names are two chips.
    private(set) var chipOrigin: [AssetRef: String] = [:]

    static func uploadKey(_ id: UUID) -> String { "upload:\(id.uuidString)" }

    func thumb(_ key: String) -> NSImage? { thumbs[key] }

    func makeThumb(key: String, url: URL) async {
        guard thumbs[key] == nil else { return }
        let img = await Task.detached(priority: .userInitiated) { () -> NSImage? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 256,
                      kCGImageSourceCreateThumbnailWithTransform: true
                  ] as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
        if let img { thumbs[key] = img }
    }

    func localURL(_ a: AssetRef, store: FondationStoreViewModel) async -> URL? {
        if let p = ComposerDebug.localPath(a) { return URL(fileURLWithPath: p) }
        if let u = localFiles[a.hashBlake3], FileManager.default.fileExists(atPath: u.path) { return u }
        let u = await store.downloadAssetForPreview(a)
        if let u { localFiles[a.hashBlake3] = u }
        return u
    }

    /// Envoi terminé : la vignette de l'envoi devient celle de la pièce, coche pendant 1,3 s.
    func promote(entryKey: String, ref: AssetRef, url: URL) {
        if let t = thumbs.removeValue(forKey: entryKey) { thumbs[ref.hashBlake3] = t }
        localFiles[ref.hashBlake3] = url
        chipOrigin[ref] = entryKey
        justUploaded.insert(ref.hashBlake3)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.3))
            _ = withAnimation(.easeOut(duration: 0.45)) { justUploaded.remove(ref.hashBlake3) }
        }
    }
}

struct MacAttachmentChipRow: View {
    @Environment(\.colorScheme) private var scheme
    let attachments: [AssetRef]
    /// Key of the draft these files belong to: the uploads of the other chats are not shown.
    let draft: String
    let store: FondationStoreViewModel
    let onAttached: DraftUploadQueue.Join
    let onRemove: (AssetRef) -> Void
    @State private var demo = ComposerDebug.attachments
    @State private var uploads = AttachmentUploads.shared
    /// This row's thumbnails among the sources of Quick Look.
    @State private var zoomID = UUID().uuidString
    private var media = MacAttachmentMedia.shared

    init(attachments: [AssetRef], draft: String, store: FondationStoreViewModel,
         onAttached: @escaping DraftUploadQueue.Join, onRemove: @escaping (AssetRef) -> Void) {
        self.attachments = attachments
        self.draft = draft
        self.store = store
        self.onAttached = onAttached
        self.onRemove = onRemove
    }

    private var all: [AssetRef] { attachments + demo }

    /// One chip of the row: an upload, then the same chip once its file is a draft attachment.
    private struct Chip: Identifiable {
        let id: String
        var asset: AssetRef?
        var upload: DraftUploadQueue.Entry?
    }

    private var chips: [Chip] {
        let all = all
        // A file added again is in the row already once the daemon has it.
        let onTheirWay = uploads.queue.files(of: draft).filter { e in !all.contains { $0 == e.ref } }
        return all.map { Chip(id: media.chipOrigin[$0] ?? "\($0.hashBlake3)/\($0.filename)", asset: $0) }
            + onTheirWay.map { Chip(id: MacAttachmentMedia.uploadKey($0.id), asset: $0.ref, upload: $0) }
    }

    static var transition: AnyTransition {
        ComposerFilesMotion.file(FMotion.reduced, .asymmetric(
            insertion: .scale(scale: 0.3, anchor: .bottom).combined(with: .opacity).combined(with: .offset(y: 16)),
            removal: .scale(scale: 0.5).combined(with: .opacity)))
    }

    var body: some View {
        let chips = chips
        VStack(alignment: .leading, spacing: 8) {
            if !chips.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(chips) { chipView($0) }
                    }
                    .padding(.vertical, 8)
                    .padding(.trailing, 10)
                }
                .scrollClipDisabled()
                .defaultScrollAnchor(.trailing, for: .sizeChanges)
                .transition(ComposerFilesMotion.file(FMotion.reduced, .opacity))
            }
            if let notice = uploads.notice, notice.draft == draft {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    Text(notice.text).textFont(12).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button { withAnimation { uploads.notice = nil } } label: { Image(systemName: "xmark").glyphFont(9, weight: .bold) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(ComposerFilesMotion.places(FMotion.reduced, .spring(response: 0.4, dampingFraction: 0.74)), value: chips.map(\.id))
        .animation(FMotion.pick(FMotion.reduced, .spring(response: 0.35, dampingFraction: 0.8)), value: uploads.notice)
        .onChange(of: attachments.count, initial: true) { _, n in uploads.draftCount = n }
    }

    /// One view for both states: two branches would play the removal, then the insertion, when an upload ends.
    private func chipView(_ chip: Chip) -> some View {
        let a = chip.asset, e = chip.upload
        return MacAttachmentChip(filename: a?.filename ?? e?.name ?? "", mime: a?.mime ?? e?.mime ?? "",
                                 sizeBytes: a?.sizeBytes ?? e?.sizeBytes ?? 0,
                                 thumb: media.thumb(a?.hashBlake3 ?? chip.id), phase: phase(chip),
                                 onTap: { tapped(chip) }, onRemove: { remove(chip) })
            .quickLookZoomSource(zoomID + chip.id)
            .task(id: a?.hashBlake3 ?? chip.id) {
                if let a {
                    guard a.mime.hasPrefix("image/"), let u = await media.localURL(a, store: store) else { return }
                    await media.makeThumb(key: a.hashBlake3, url: u)
                } else if let e, e.mime.hasPrefix("image/") {
                    await media.makeThumb(key: chip.id, url: e.url)
                }
            }
            .contextMenu {
                if a != nil {
                    Button("Quick Look") { tapped(chip) }
                    Button("Remove", role: .destructive) { remove(chip) }
                }
            }
            .transition(Self.transition)
    }

    private func phase(_ chip: Chip) -> MacAttachmentChip.Phase {
        if let a = chip.asset { return media.justUploaded.contains(a.hashBlake3) ? .done : .ready }
        guard let e = chip.upload else { return .ready }
        return e.failed ? .failed : .uploading(e.progress)
    }

    private func tapped(_ chip: Chip) {
        if let a = chip.asset {
            Task {
                guard let u = await media.localURL(a, store: store) else { NSSound.beep(); return }
                QuickLookZoom.shared.show(u, from: zoomID + chip.id)
            }
        } else if let e = chip.upload, e.failed {
            uploads.retry(e, store: store, join: onAttached)
        }
    }

    private func remove(_ chip: Chip) {
        withAnimation(ComposerFilesMotion.places(FMotion.reduced, FMotion.spring)) {
            if let e = chip.upload {
                uploads.queue.remove(e.id)
            } else if let a = chip.asset {
                if demo.contains(a) { demo.removeAll { $0 == a } } else { onRemove(a) }
            }
        }
    }
}

/// What the main composer holds: its text, its files, and those still on their way to its draft (#25).
@MainActor
struct ComposerField {
    let cx: ComposerExtras
    @Binding var text: String
    @Binding var attachments: [AssetRef]
    /// Key of what the field shows: the draft of its chat, or the queued message edited in it (#16).
    let shown: String
    /// Key of the draft of the chat on screen, and the project of a new chat.
    let chat: String
    let projectId: String?

    private var queue: DraftUploadQueue { AttachmentUploads.shared.queue }
    private var editsQueued: Bool { shown.hasPrefix(ComposerDraftStore.editKey("")) }

    /// The draft new files join. A queued message takes no new file: they go to its chat.
    var draft: String { editsQueued ? chat : shown }
    /// Chips in the row: files sent and files on their way.
    var fileCount: Int { attachments.count + queue.files(of: draft).count }
    /// The files a message sent now waits for. Nil: a queued message waits for none.
    var wait: DraftUploadQueue.Wait? { editsQueued ? nil : queue.wait(for: draft) }
    var hasMessage: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || wait?.holds == true
    }

    /// Replaces what it holds. When files come or go its height moves, it does not jump.
    func fill(_ newText: String, _ files: [AssetRef] = []) {
        cx.cancelHeld()
        withAnimation(attachments.isEmpty && files.isEmpty ? nil : ComposerFilesMotion.places(FMotion.reduced, FMotion.spring)) {
            text = newText
            attachments = [AssetRef]().addingFiles(files)
        }
    }

    /// Files that arrived: in their draft on this Mac, and in the field when it shows that draft. The window of the
    /// field may be closed by then: the next one reads the draft.
    func add(_ files: [AssetRef], to key: String) {
        ComposerDraftStore.shared.attach(files, to: key, projectId: key == ComposerDraftStore.newThreadKey ? projectId : nil)
        if key == shown {
            attachments = attachments.addingFiles(files)
            return
        }
        if editsQueued, key == chat, !cx.goingOn.contains(key) { ToastCenter.shared.show(.info, "File kept for your next message") }
    }
}

struct MacAttachmentChip: View {
    enum Phase: Equatable { case uploading(Double), failed, ready, done }
    @Environment(\.colorScheme) private var scheme
    let filename: String
    let mime: String
    let sizeBytes: UInt64
    let thumb: NSImage?
    let phase: Phase
    let onTap: () -> Void
    let onRemove: () -> Void
    @State private var hover = false

    private var kind: AttachmentKind { .of(filename: filename, mime: mime) }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }

    var body: some View {
        Button(action: onTap) {
            Group { kind == .image ? AnyView(imageBody) : AnyView(cardBody) }
                .scaleEffect(hover && !FMotion.reduced ? 1.03 : 1)
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(accessibilityText)
        .overlay(shape.strokeBorder(phase == .failed ? Color.red.opacity(0.85) : Color.primary.opacity(0.12), lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            Button(action: onRemove) {
                Image(systemName: "xmark").glyphFont(8, weight: .bold).foregroundStyle(.white)
                    .frame(width: 18, height: 18).background(Color.black.opacity(0.7), in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .offset(x: 7, y: -7)
            .opacity(hover || phase == .failed ? 1 : 0.85)
            .accessibilityLabel("Remove \(filename)")
        }
        .onHover { h in withAnimation(FMotion.spring) { hover = h } }
    }

    private var helpText: String {
        switch phase {
        case .failed: "Upload failed. Click to retry."
        case .uploading: "Uploading \(filename)"
        default: filename
        }
    }

    private var accessibilityText: String {
        switch phase {
        case let .uploading(p): "Uploading \(filename), \(Int(p * 100))%"
        case .failed: "Retry upload for \(filename)"
        case .ready, .done: kind == .image ? "Preview \(filename)" : "Preview \(filename)"
        }
    }

    private var imageBody: some View {
        ZStack {
            if let thumb {
                Image(nsImage: thumb).resizable().scaledToFill()
            } else {
                Color.primary.opacity(0.08)
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
            status(size: 26)
        }
        .frame(width: 64, height: 64)
        .clipShape(shape)
    }

    private var cardBody: some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(kind.tint.opacity(0.16))
                Image(systemName: kind.symbol).glyphFont(15, weight: .semibold).foregroundStyle(kind.tint)
                status(size: 22).clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(filename).textFont(12.5, weight: .semibold).lineLimit(1).truncationMode(.middle)
                Text(subtitle).textFont(11).foregroundStyle(phase == .failed ? Color.red : .secondary).lineLimit(1)
                    .contentTransition(.numericText())
            }
            .frame(maxWidth: 140, alignment: .leading)
        }
        .padding(.leading, 9).padding(.trailing, 12)
        .frame(height: 56)
        .background(shape.fill(Color.primary.opacity(scheme == .dark ? 0.07 : 0.045)))
        .contentShape(shape)
    }

    private var subtitle: String {
        let badge = AttachmentKind.badge(filename: filename, mime: mime)
        switch phase {
        case let .uploading(p): return p > 0.02 ? "Uploading \(Int(p * 100))%" : "Uploading…"
        case .failed: return "Failed · Click to retry"
        case .ready, .done: return sizeBytes > 0 ? "\(badge) · \(AttachmentLimits.byteLabel(sizeBytes))" : badge
        }
    }

    @ViewBuilder
    private func status(size: CGFloat) -> some View {
        switch phase {
        case let .uploading(p):
            ZStack { Color.black.opacity(0.38); MacProgressRing(progress: p).frame(width: size, height: size) }
                .transition(.opacity)
        case .failed:
            ZStack {
                Color.red.opacity(0.35)
                Image(systemName: "arrow.clockwise").font(.system(size: size * 0.5, weight: .bold)).foregroundStyle(.white)
            }
            .transition(.opacity)
        case .done:
            ZStack {
                Color.black.opacity(0.22)
                Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.green).font(.system(size: size * 0.85))
            }
            .transition(FMotion.reduced ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
        case .ready:
            EmptyView()
        }
    }
}

struct MacProgressRing: View {
    let progress: Double
    @State private var spin = false

    var body: some View {
        let known = progress > 0.02
        ZStack {
            Circle().stroke(Color.white.opacity(0.28), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: known ? min(progress, 1) : 0.28)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(known ? -90 : (spin ? 270 : -90)))
                .animation(known ? .easeOut(duration: 0.3) : FMotion.looping(.linear(duration: 0.9).repeatForever(autoreverses: false)),
                           value: known ? progress : (spin ? 1 : 0))
        }
        .onAppear { spin = true }
    }
}

enum MacAttachmentIntake {
    #if DEBUG
    @MainActor private static var picked = 0
    #endif

    /// Image collée : écrite dans un fichier temporaire pour suivre le même chemin d'envoi que les fichiers.
    static func temporaryFile(data: Data, name: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fondation-paste/\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        return (try? data.write(to: url, options: .atomic)) != nil ? url : nil
    }

    /// Fenêtre de choix "Photos…" : images et vidéos seulement, sélection multiple.
    @MainActor static func pickPhotos() -> [URL] {
        #if DEBUG
        // E2E bench: each choice of "Photos…" gives the next file of FONDATION_PICK_PHOTOS ("path|path"), without the panel.
        if let files = ComposerDebug.list("FONDATION_PICK_PHOTOS") {
            defer { picked += 1 }
            return picked < files.count ? [URL(fileURLWithPath: files[picked])] : []
        }
        #endif
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .movie]
        panel.message = "Choose photos to attach"
        if let pics = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first { panel.directoryURL = pics }
        return panel.runModal() == .OK ? panel.urls : []
    }
}
