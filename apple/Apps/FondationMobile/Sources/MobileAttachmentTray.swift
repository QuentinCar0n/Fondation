import FondationKit
import Photos
import PhotosUI
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Pièces jointes du composer iOS :
// - plateau "Add to message" ouvert par + (popover sur iPad, feuille Liquid Glass sur iPhone) : bande de
//   photos récentes (PHAsset après autorisation, sélection multiple), puis Camera / Photos / Files / Paste ;
// - bande de puces au-dessus du composer : vignettes 60 pt, cartes de documents (icône du type, nom,
//   taille), anneau de progression, coche qui s'efface, état d'échec avec Retry, retrait à ressort ;
// - aperçu plein écran : image zoomable (transition zoom depuis la puce) ou QuickLook ;
// - dépôt glisser-déposer sur le composer, collage d'images et de fichiers ;
// - limites T3 (FondationKit AttachmentLimits) affichées en ligne, sans alerte.

/// Fichier entrant avant envoi au daemon.
struct MobileIncomingFile: Sendable {
    var filename: String
    var mime: String
    var data: Data
    var isImage: Bool { mime.hasPrefix("image/") }
}

// MARK: - Lecture et normalisation

@MainActor
enum MobileAttachmentIntake {
    /// Réglage Settings > "Resize image attachments" (2000 px au plus sur le grand côté).
    nonisolated static var resizeImages: Bool { UserDefaults.standard.object(forKey: "fondation.mobile.resizeImages") as? Bool ?? true }
    /// Fichiers illisibles pendant la lecture, rendus par `admit` avec les refus de limite (textes T3).
    static var readWarnings: [IntakeWarning] = []

    /// HEIC / HEIF en JPEG (les fournisseurs ne les lisent pas), réduction à 2000 px si le réglage est actif.
    static func normalize(_ files: [MobileIncomingFile]) async -> [MobileIncomingFile] {
        let resize = resizeImages
        return await Task.detached(priority: .userInitiated) {
            files.map { normalizeOne($0, resize: resize) }
        }.value
    }

    nonisolated private static func normalizeOne(_ f: MobileIncomingFile, resize: Bool) -> MobileIncomingFile {
        guard f.isImage, f.mime != "image/gif", f.mime != "image/svg+xml", let img = UIImage(data: f.data) else { return f }
        // HEIC, HEIF, TIFF, BMP : JPEG, seul format lu par tous les fournisseurs.
        let heic = !IncomingShareIntake.supportedImageMimeTypes.contains(f.mime)
        let px = CGSize(width: img.size.width * img.scale, height: img.size.height * img.scale)
        let longest = max(px.width, px.height)
        let limit = AttachmentLimits.resizeLongestEdge
        let shrink = resize && longest > limit
        guard heic || shrink else { return f }
        let factor = shrink ? limit / longest : 1
        let target = CGSize(width: (px.width * factor).rounded(), height: (px.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let png = f.mime == "image/png"
        format.opaque = !png
        let out = UIGraphicsImageRenderer(size: target, format: format).image { _ in img.draw(in: CGRect(origin: .zero, size: target)) }
        let base = (f.filename as NSString).deletingPathExtension
        if png, let d = out.pngData() { return MobileIncomingFile(filename: base + ".png", mime: "image/png", data: d) }
        guard let d = out.jpegData(compressionQuality: 0.86) else { return f }
        return MobileIncomingFile(filename: base + ".jpg", mime: "image/jpeg", data: d)
    }

    static func load(photos: [PhotosPickerItem]) async -> [MobileIncomingFile] {
        var out: [MobileIncomingFile] = []
        for (i, item) in photos.enumerated() {
            let type = item.supportedContentTypes.first { $0.conforms(to: .image) || $0.conforms(to: .movie) } ?? item.supportedContentTypes.first
            guard let data = try? await item.loadTransferable(type: Data.self) else {
                readWarnings.append(.failedToRead(name: "Photo\(i + 1)")); continue
            }
            if let type, !type.conforms(to: .image), !type.conforms(to: .movie) {
                readWarnings.append(.unsupportedFileType(name: "Photo\(i + 1)")); continue
            }
            let ext = type?.preferredFilenameExtension ?? "jpg"
            out.append(.init(filename: "Photo\(i + 1).\(ext)", mime: type?.preferredMIMEType ?? "image/jpeg", data: data))
        }
        return out
    }

    /// Plafond de lecture d'une image avant normalisation (une image plus lourde que la limite T3 peut
    /// repasser dessous une fois convertie ou réduite). Les autres fichiers : `AttachmentLimits.maxFileBytes`.
    nonisolated private static var imageReadCap: Int { 4 * AttachmentLimits.maxFileBytes }

    /// Photos choisies dans la bande du plateau (originaux, iCloud autorisé). Une ressource à la fois, lue
    /// en flux et abandonnée dès que le plafond est dépassé : un original de plusieurs Go n'entre jamais
    /// en mémoire. Chaque image est normalisée avant de lire la suivante.
    static func load(assets: [PHAsset]) async -> [MobileIncomingFile] {
        var out: [MobileIncomingFile] = []
        for (i, a) in assets.enumerated() {
            let fallback = "Photo\(i + 1)"
            let resources = PHAssetResource.assetResources(for: a)
            let base = resources.first.map { ($0.originalFilename as NSString).deletingPathExtension } ?? fallback
            let isVideo = a.mediaType == .video
            // Rendu courant (retouches comprises) s'il existe, sinon l'original.
            let wanted: [PHAssetResourceType] = isVideo ? [.fullSizeVideo, .video] : [.fullSizePhoto, .photo, .alternatePhoto]
            var resource: PHAssetResource?
            for t in wanted {
                if let found = resources.first(where: { $0.type == t }) { resource = found; break }
            }
            var file: MobileIncomingFile?
            var streamFailed = resource == nil
            if let resource {
                let type = UTType(resource.uniformTypeIdentifier) ?? (isVideo ? UTType.quickTimeMovie : UTType.jpeg)
                let name = "\(base).\(type.preferredFilenameExtension ?? (isVideo ? "mov" : "jpg"))"
                let mime = type.preferredMIMEType ?? (isVideo ? "video/quicktime" : "image/jpeg")
                let cap = isVideo ? AttachmentLimits.maxFileBytes : imageReadCap
                let r: MobileAssetStreamResult = await withCheckedContinuation { c in
                    startStream(resource, cap: cap, continuation: c)
                }
                switch r {
                case .tooLarge:
                    // Même texte que le refus de limite d'`admit`.
                    readWarnings.append(isVideo ? .fileTooLarge(name: name, limit: AttachmentLimits.maxFileBytes) : .imageTooLarge(name: name))
                    continue
                case .failed:
                    streamFailed = true
                case let .data(d):
                    if d.isEmpty { streamFailed = true } else { file = MobileIncomingFile(filename: name, mime: mime, data: d) }
                }
            }
            // Repli sur l'ancien chemin (image seulement) quand la ressource manque ou ne se lit pas.
            if file == nil, streamFailed, !isVideo {
                let opts = PHImageRequestOptions()
                opts.isNetworkAccessAllowed = true
                opts.version = .current
                opts.deliveryMode = .highQualityFormat
                let r: MobileAssetImageData? = await withCheckedContinuation { c in
                    startImageData(a, options: opts, continuation: c)
                }
                if let r {
                    let type = UTType(r.uti) ?? .jpeg
                    file = MobileIncomingFile(filename: "\(base).\(type.preferredFilenameExtension ?? "jpg")",
                                              mime: type.preferredMIMEType ?? "image/jpeg", data: r.data)
                }
            }
            guard let loaded = file else { readWarnings.append(.failedToRead(name: fallback)); continue }
            if loaded.isImage {
                out.append(await normalize([loaded]).first ?? loaded)
            } else {
                out.append(loaded)
            }
        }
        return out
    }

    /// Lance la lecture en flux d'une ressource. Hors acteur : les rappels PhotoKit arrivent sur une file
    /// du framework, ils sont `@Sendable` et ne touchent que la boîte verrouillée.
    nonisolated private static func startStream(_ resource: PHAssetResource, cap: Int,
                                                continuation: CheckedContinuation<MobileAssetStreamResult, Never>) {
        let box = MobileAssetStreamBox(cap: cap, continuation: continuation)
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        let onData: @Sendable (Data) -> Void = { chunk in box.receive(chunk) }
        let onDone: @Sendable (Error?) -> Void = { error in box.complete(failed: error != nil) }
        let id = PHAssetResourceManager.default().requestData(for: resource, options: opts,
                                                              dataReceivedHandler: onData, completionHandler: onDone)
        box.started(id)
    }

    /// Ancien chemin image (PHImageManager), rappel `@Sendable` construit hors acteur.
    nonisolated private static func startImageData(_ asset: PHAsset, options: PHImageRequestOptions,
                                                   continuation: CheckedContinuation<MobileAssetImageData?, Never>) {
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { @Sendable d, uti, _, _ in
            continuation.resume(returning: d.map { MobileAssetImageData(data: $0, uti: uti ?? UTType.jpeg.identifier) })
        }
    }

    /// Fichiers choisis dans Files, déposés ou collés. Un fichier à la fois, hors du fil principal ;
    /// la taille est lue avant le contenu, un fichier trop lourd est refusé sans être lu.
    static func load(urls: [URL]) async -> [MobileIncomingFile] {
        var out: [MobileIncomingFile] = []
        for url in urls {
            let r = await Task.detached(priority: .userInitiated) { readOne(url) }.value
            switch r {
            case let .file(f): out.append(f)
            case let .warning(w): readWarnings.append(w)
            }
        }
        return out
    }

    /// Lecture d'un fichier, hors acteur. L'accès de portée de sécurité couvre la mesure et la lecture.
    nonisolated private static func readOne(_ url: URL) -> MobileURLRead {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        let mime = AttachmentLimits.mime(for: name)
        let isImage = mime.hasPrefix("image/")
        let cap = isImage ? imageReadCap : AttachmentLimits.maxFileBytes
        // Même texte que le refus de limite d'`admit`.
        let tooLarge: IntakeWarning = isImage ? .imageTooLarge(name: name) : .fileTooLarge(name: name, limit: AttachmentLimits.maxFileBytes)
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .totalFileAllocatedSizeKey])
        // Dossier : illisible, comme avant (la lecture échouait).
        if values?.isDirectory == true { return .warning(.unreadable(name: name)) }
        if let size = values?.fileSize ?? values?.totalFileAllocatedSize, size > cap { return .warning(tooLarge) }
        // Taille inconnue ou sous la limite : lecture projetée en mémoire, puis contrôle de la taille réelle.
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return .warning(.unreadable(name: name)) }
        if data.isEmpty { return .warning(.emptyOrUnreadable(name: name)) }
        if data.count > cap { return .warning(tooLarge) }
        return .file(MobileIncomingFile(filename: name, mime: mime, data: data))
    }

    /// Glisser-déposer et presse-papiers. Un simple texte (sans nom de fichier) est laissé au champ de saisie.
    static func load(providers: [NSItemProvider]) async -> [MobileIncomingFile] {
        var out: [MobileIncomingFile] = []
        for (i, p) in providers.enumerated() {
            if let f = await load(provider: p, index: i) { out.append(f) }
        }
        return out
    }

    private static func load(provider p: NSItemProvider, index: Int) async -> MobileIncomingFile? {
        let types = p.registeredContentTypes
        if types.contains(where: { $0.conforms(to: .fileURL) }), let url = await fileURL(p) {
            return await load(urls: [url]).first
        }
        let textOnly = types.allSatisfy { $0.conforms(to: .text) || $0.conforms(to: .url) }
        if textOnly && p.suggestedName == nil { return nil }
        guard let type = types.first(where: { $0.conforms(to: .image) }) ?? types.first(where: { !$0.conforms(to: .url) }) ?? types.first,
              let data = await data(p, type: type) else { return nil }
        let ext = type.preferredFilenameExtension ?? "dat"
        var name = p.suggestedName ?? (type.conforms(to: .image) ? "Image\(index + 1)" : "File\(index + 1)")
        if (name as NSString).pathExtension.isEmpty { name += ".\(ext)" }
        return .init(filename: name, mime: type.preferredMIMEType ?? AttachmentLimits.mime(for: name), data: data)
    }

    private static func data(_ p: NSItemProvider, type: UTType) async -> Data? {
        await withCheckedContinuation { c in
            _ = p.loadDataRepresentation(for: type) { d, _ in c.resume(returning: d) }
        }
    }

    private static func fileURL(_ p: NSItemProvider) async -> URL? {
        await withCheckedContinuation { c in
            _ = p.loadObject(ofClass: URL.self) { u, _ in c.resume(returning: u?.isFileURL == true ? u : nil) }
        }
    }

    /// Le presse-papiers contient une image ou un fichier (détection sans lecture, pas d'invite système).
    static var pasteboardHasAttachment: Bool {
        let pb = UIPasteboard.general
        if pb.hasImages { return true }
        let ids = [UTType.pdf, .fileURL, .zip, .movie, .mpeg4Movie, .quickTimeMovie, .spreadsheet, .presentation].map(\.identifier)
        return pb.contains(pasteboardTypes: ids)
    }

    static func readPasteboard() async -> [MobileIncomingFile] {
        await load(providers: UIPasteboard.general.itemProviders)
    }

    /// Limites T3 : garde ce qui tient, message doux pour le reste.
    static func admit(_ files: [MobileIncomingFile], existingCount: Int, existingImageBytes: Int) -> (accepted: [MobileIncomingFile], message: String?) {
        var warnings = readWarnings
        readWarnings = []
        // Image sans équivalent fournisseur après conversion (T3 attachmentUpload « Unsupported image type »).
        let sendable = files.filter { f in
            let ok = !f.isImage || f.mime == "image/svg+xml" || IncomingShareIntake.supportedImageMimeTypes.contains(f.mime)
            if !ok { warnings.append(.unsupportedUploadImageType(name: f.filename)) }
            return ok
        }
        let v = AttachmentLimits.check(sendable.map { .init(filename: $0.filename, mime: $0.mime, bytes: $0.data.count) },
                                       existingCount: existingCount, existingImageBytes: existingImageBytes)
        let lines = [IncomingShareIntake.message(warnings), AttachmentLimits.message(v.rejections)].compactMap { $0 }
        return (v.accepted.map { sendable[$0] }, lines.isEmpty ? nil : lines.joined(separator: "\n"))
    }
}

// MARK: - Lecture bornée (types internes)

/// Résultat de la lecture d'un fichier choisi.
private enum MobileURLRead: Sendable {
    case file(MobileIncomingFile)
    case warning(IntakeWarning)
}

/// Résultat de la lecture en flux d'une ressource de la photothèque.
private enum MobileAssetStreamResult: Sendable {
    case data(Data)
    case tooLarge
    case failed
}

/// Donnée image rendue par PHImageManager, avec son type.
private struct MobileAssetImageData: Sendable {
    let data: Data
    let uti: String
}

/// État partagé entre les rappels PhotoKit (file du framework) : tampon borné, reprise unique de la
/// continuation, annulation de la requête dès le dépassement.
private final class MobileAssetStreamBox: @unchecked Sendable {
    private let lock = NSLock()
    private let cap: Int
    private let continuation: CheckedContinuation<MobileAssetStreamResult, Never>
    private var buffer = Data()
    private var done = false
    private var requestID: PHAssetResourceDataRequestID?

    init(cap: Int, continuation: CheckedContinuation<MobileAssetStreamResult, Never>) {
        self.cap = cap
        self.continuation = continuation
    }

    /// Identifiant connu après le lancement : annule si le flux a déjà dépassé le plafond.
    func started(_ id: PHAssetResourceDataRequestID) {
        lock.lock()
        requestID = id
        let cancel = done
        lock.unlock()
        if cancel { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    func receive(_ chunk: Data) {
        lock.lock()
        if done { lock.unlock(); return }
        if buffer.count + chunk.count <= cap {
            buffer.append(chunk)
            lock.unlock()
            return
        }
        done = true
        buffer = Data()
        let id = requestID
        lock.unlock()
        continuation.resume(returning: .tooLarge)
        if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    func complete(failed: Bool) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        let data = buffer
        buffer = Data()
        lock.unlock()
        continuation.resume(returning: failed ? .failed : .data(data))
    }
}

// MARK: - Vignettes, fichiers locaux, avis

/// Vignettes et copies locales des pièces jointes du brouillon (aperçu instantané, sans retéléchargement).
@MainActor @Observable
final class MobileAttachmentMedia {
    static let shared = MobileAttachmentMedia()
    private(set) var thumbs: [String: UIImage] = [:]
    private(set) var localFiles: [String: URL] = [:]
    /// Pièces qui viennent d'arriver : coche verte qui s'efface.
    private(set) var justUploaded: Set<String> = []
    /// Avis de limite affiché sous la bande (s'efface seul).
    private(set) var notice: String?
    private var noticeToken = 0

    static func uploadKey(_ id: UUID) -> String { "upload:\(id.uuidString)" }

    func thumb(_ key: String) -> UIImage? { thumbs[key] }

    func makeThumb(key: String, data: Data) async {
        guard thumbs[key] == nil else { return }
        let img = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 180, height: 180))
        }.value
        if let img { thumbs[key] = img }
    }

    func loadThumb(_ asset: AssetRef, store: FondationStoreViewModel) async {
        guard thumbs[asset.hashBlake3] == nil, asset.mime.hasPrefix("image/") else { return }
        guard let url = await localURL(asset, store: store), let data = try? Data(contentsOf: url) else { return }
        await makeThumb(key: asset.hashBlake3, data: data)
    }

    func localURL(_ asset: AssetRef, store: FondationStoreViewModel) async -> URL? {
        if let u = localFiles[asset.hashBlake3], FileManager.default.fileExists(atPath: u.path) { return u }
        let u = await store.downloadAssetForPreview(asset)
        if let u { localFiles[asset.hashBlake3] = u }
        return u
    }

    /// Envoi terminé : la vignette passe de l'envoi à la pièce, copie locale pour l'aperçu, coche.
    func promote(upload id: UUID, ref: AssetRef, data: Data) {
        let key = Self.uploadKey(id)
        if let t = thumbs.removeValue(forKey: key) { thumbs[ref.hashBlake3] = t }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fondation-preview/\(ref.hashBlake3)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(ref.filename.replacingOccurrences(of: "/", with: "_"))
        if (try? data.write(to: file, options: .atomic)) != nil { localFiles[ref.hashBlake3] = file }
        justUploaded.insert(ref.hashBlake3)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.3))
            _ = withAnimation(.easeOut(duration: 0.45)) { justUploaded.remove(ref.hashBlake3) }
        }
    }

    func show(notice text: String?) {
        guard let text else { return }
        noticeToken += 1
        let token = noticeToken
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { notice = text }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            if noticeToken == token { withAnimation(.easeOut(duration: 0.3)) { notice = nil } }
        }
    }

    func dismissNotice() { withAnimation(.easeOut(duration: 0.25)) { notice = nil } }
}

/// Avis de limite, doux et en ligne (pas d'alerte).
struct MobileAttachmentNoticeView: View {
    private var media = MobileAttachmentMedia.shared

    var body: some View {
        if let text = media.notice {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill").font(.system(size: 13)).foregroundStyle(.orange)
                Text(text).font(.system(size: 12)).foregroundStyle(T3M.fg.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { media.dismissNotice() } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(T3M.muted)
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.25), lineWidth: 1))
            .padding(.horizontal, 12).padding(.top, 10)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .combine)
        }
    }
}

// MARK: - Bande de puces

struct MobileAttachmentChipRow: View {
    let store: FondationStoreViewModel
    let queue: MobileScreensUploadQueue
    let assets: [AssetRef]
    /// Puces posées hors du composer (composer replié) : chacune porte son verre.
    var floating = false
    let onRemove: (AssetRef) -> Void
    let onRetry: (UUID) -> Void
    @Namespace private var zoom
    @State private var previewing: MobileAttachmentPreviewTarget?
    private var media = MobileAttachmentMedia.shared

    init(store: FondationStoreViewModel, queue: MobileScreensUploadQueue, assets: [AssetRef], floating: Bool = false,
         onRemove: @escaping (AssetRef) -> Void, onRetry: @escaping (UUID) -> Void) {
        self.store = store
        self.queue = queue
        self.assets = assets
        self.floating = floating
        self.onRemove = onRemove
        self.onRetry = onRetry
    }

    private var identity: [String] { queue.items.map { $0.id.uuidString } + assets.map(\.hashBlake3) }

    static let insertion: AnyTransition = .asymmetric(
        insertion: .scale(scale: 0.25, anchor: .bottom).combined(with: .opacity).combined(with: .offset(y: 28)),
        removal: .scale(scale: 0.4).combined(with: .opacity))

    var body: some View {
        HStack(spacing: 10) {
            ForEach(queue.items) { item in
                let key = MobileAttachmentMedia.uploadKey(item.id)
                MobileAttachmentChip(filename: item.filename, mime: item.mime, sizeBytes: UInt64(item.data.count),
                                     thumb: media.thumb(key),
                                     state: item.failed.map { .failed($0) } ?? .uploading(item.progress), floating: floating,
                                     onTap: { if item.failed != nil { onRetry(item.id) } },
                                     onRemove: { withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { queue.remove(item.id) } })
                    .task(id: item.id) { if item.mime.hasPrefix("image/") { await media.makeThumb(key: key, data: item.data) } }
                    .transition(Self.insertion)
            }
            ForEach(0..<queue.preparing, id: \.self) { _ in
                ProgressView()
                    .frame(width: 60, height: 60)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityElement()
                    .accessibilityLabel("Preparing pasted image")
            }
            ForEach(assets, id: \.hashBlake3) { a in
                MobileAttachmentChip(filename: a.filename, mime: a.mime, sizeBytes: a.sizeBytes,
                                     thumb: media.thumb(a.hashBlake3),
                                     state: media.justUploaded.contains(a.hashBlake3) ? .done : .ready, floating: floating,
                                     onTap: { previewing = MobileAttachmentPreviewTarget(asset: a) },
                                     onRemove: { withAnimation(.spring(response: 0.35, dampingFraction: 0.78)) { onRemove(a) } })
                    .matchedTransitionSource(id: a.hashBlake3, in: zoom)
                    .task(id: a.hashBlake3) { await media.loadThumb(a, store: store) }
                    .contextMenu {
                        Button { previewing = MobileAttachmentPreviewTarget(asset: a) } label: { Label("Preview", systemImage: "eye") }
                        Button(role: .destructive) { withAnimation(.spring(response: 0.35, dampingFraction: 0.78)) { onRemove(a) } } label: {
                            Label("Remove", systemImage: "trash")
                        }
                    }
                    .transition(Self.insertion)
            }
        }
        .padding(.vertical, 8)
        .animation(.spring(response: 0.42, dampingFraction: 0.72), value: identity)
        .sensoryFeedback(trigger: identity.count) { old, new in new > old ? .impact(weight: .light, intensity: 0.8) : nil }
        .fullScreenCover(item: $previewing) { t in
            MobileAttachmentPreviewScreen(store: store, asset: t.asset, onRemove: { onRemove(t.asset) })
                .navigationTransition(.zoom(sourceID: t.asset.hashBlake3, in: zoom))
        }
    }
}

/// Une puce : vignette carrée pour une image, carte pour un document.
struct MobileAttachmentChip: View {
    enum Phase: Equatable { case uploading(Double), failed(String), ready, done }

    let filename: String
    let mime: String
    let sizeBytes: UInt64
    let thumb: UIImage?
    let phase: Phase
    let floating: Bool
    let onTap: () -> Void
    let onRemove: () -> Void

    init(filename: String, mime: String, sizeBytes: UInt64, thumb: UIImage?, state: Phase, floating: Bool,
         onTap: @escaping () -> Void, onRemove: @escaping () -> Void) {
        self.filename = filename
        self.mime = mime
        self.sizeBytes = sizeBytes
        self.thumb = thumb
        self.phase = state
        self.floating = floating
        self.onTap = onTap
        self.onRemove = onRemove
    }

    private var kind: AttachmentKind { .of(filename: filename, mime: mime) }
    private var isImage: Bool { kind == .image }
    private var failed: String? { if case let .failed(r) = phase { r } else { nil } }
    private static let radius: CGFloat = 14
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Self.radius, style: .continuous) }

    var body: some View {
        Button(action: onTap) { isImage ? AnyView(imageBody) : AnyView(documentBody) }
            .buttonStyle(MobileChipPressStyle())
            .accessibilityLabel(accessibilityText)
            .accessibilityHint(failed ?? "")
            .overlay(shape.strokeBorder(failed != nil ? Color.red.opacity(0.85) : Color.white.opacity(0.10), lineWidth: failed != nil ? 1.5 : 1))
            .overlay(alignment: .topTrailing) { removeButton }
    }

    private var accessibilityText: String {
        switch phase {
        case let .uploading(p): "Uploading \(filename), \(MobileScreensUploadQueue.percent(p))%"
        case .failed: "Retry uploading \(filename)"
        case .ready, .done: "Open \(filename)"
        }
    }

    private var imageBody: some View {
        ZStack {
            if let thumb {
                Image(uiImage: thumb).resizable().scaledToFill()
            } else {
                Color.primary.opacity(0.08)
                Image(systemName: "photo").font(.system(size: 18)).foregroundStyle(.secondary)
            }
            statusOverlay(size: 28)
        }
        .frame(width: 60, height: 60)
        .clipShape(shape)
        .background(chipBackground)
    }

    private var documentBody: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(kind.tint.opacity(0.18))
                Image(systemName: kind.symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(kind.tint)
                statusOverlay(size: 24).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                // [w4] Enregistrement « Raw audio » : « Audio » (T3 ComposerAttachmentThumbnail).
                Text(W4RawAudio.displayName(filename: filename, mime: mime)).font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.fg)
                    .lineLimit(1).truncationMode(.middle)
                Text(subtitle).font(.system(size: 11)).foregroundStyle(failed != nil ? Color.red : T3M.muted).lineLimit(1)
                    .contentTransition(.numericText())
            }
            .frame(maxWidth: 118, alignment: .leading)
        }
        .padding(.leading, 10).padding(.trailing, 14)
        .frame(height: 60)
        .background(chipBackground)
        .clipShape(shape)
    }

    private var subtitle: String {
        let badge = AttachmentKind.badge(filename: filename, mime: mime)
        switch phase {
        case let .uploading(p): return p > 0.02 ? "Uploading \(MobileScreensUploadQueue.percent(p))%" : "Uploading…"
        case .failed: return "Failed · Tap to retry"
        case .ready, .done: return sizeBytes > 0 ? "\(badge) · \(AttachmentLimits.byteLabel(sizeBytes))" : badge
        }
    }

    @ViewBuilder
    private var chipBackground: some View {
        if floating {
            if #available(iOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: shape)
            } else {
                shape.fill(.ultraThinMaterial)
            }
        } else {
            shape.fill(Color.primary.opacity(0.07))
        }
    }

    @ViewBuilder
    private func statusOverlay(size: CGFloat) -> some View {
        switch phase {
        case let .uploading(p):
            ZStack {
                Color.black.opacity(0.38)
                MobileProgressRing(progress: p).frame(width: size, height: size)
            }
            .transition(.opacity)
        case .failed:
            ZStack {
                Color.red.opacity(0.35)
                Image(systemName: "arrow.clockwise").font(.system(size: size * 0.55, weight: .bold)).foregroundStyle(.white)
            }
            .transition(.opacity)
        case .done:
            ZStack {
                Color.black.opacity(0.25)
                Image(systemName: "checkmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.green)
                    .font(.system(size: size * 0.85))
            }
            .transition(.scale(scale: 0.6).combined(with: .opacity))
        case .ready:
            EmptyView()
        }
    }

    private var removeButton: some View {
        Button(action: onRemove) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Color.black.opacity(0.72), in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .offset(x: 10, y: -10)
        .accessibilityLabel("Remove \(filename)")
    }
}

/// Appui : légère réduction à ressort.
private struct MobileChipPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

/// Anneau de progression ; tourne tant que la part envoyée est inconnue.
struct MobileProgressRing: View {
    let progress: Double
    @State private var spin = false

    var body: some View {
        let known = progress > 0.02
        ZStack {
            Circle().stroke(Color.white.opacity(0.28), lineWidth: 3)
            Circle()
                .trim(from: 0, to: known ? min(progress, 1) : 0.28)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(known ? -90 : (spin ? 270 : -90)))
                .animation(known ? .easeOut(duration: 0.3) : .linear(duration: 0.9).repeatForever(autoreverses: false), value: known ? progress : (spin ? 1 : 0))
        }
        .onAppear { spin = true }
    }
}

// MARK: - Aperçu plein écran

struct MobileAttachmentPreviewTarget: Identifiable, Equatable {
    let asset: AssetRef
    var id: String { asset.hashBlake3 }
}

struct MobileAttachmentPreviewScreen: View {
    let store: FondationStoreViewModel
    let asset: AssetRef
    let onRemove: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var url: URL?
    @State private var image: UIImage?
    @State private var failed = false
    @State private var sharing = false

    private var isImage: Bool { AttachmentKind.of(asset) == .image }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if isImage, let image {
                MobileZoomableImage(image: image).ignoresSafeArea()
            } else if !isImage, let url {
                MobileQuickLookView(url: url).ignoresSafeArea(edges: .bottom).padding(.top, 52)
            } else if failed {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 28)).foregroundStyle(.white.opacity(0.7))
                    Text("Could not open \(asset.filename)").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    Button("Try again") { failed = false; Task { await load() } }.buttonStyle(.bordered).tint(.white)
                }
            } else if let thumb = MobileAttachmentMedia.shared.thumb(asset.hashBlake3) {
                Image(uiImage: thumb).resizable().scaledToFit().ignoresSafeArea()
            } else {
                ProgressView().tint(.white)
            }
        }
        .overlay(alignment: .top) { topBar }
        .statusBarHidden(isImage)
        .task { await load() }
        .sheet(isPresented: $sharing) {
            if let url { MobileFilesShareSheet(items: [url]).presentationDetents([.medium, .large]) }
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            glassButton("xmark", label: "Done") { dismiss() }
            Spacer()
            VStack(spacing: 1) {
                Text(asset.filename).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Text("Draft attachment · \(AttachmentLimits.byteLabel(asset.sizeBytes))").font(.system(size: 11)).opacity(0.7)
            }
            .foregroundStyle(.white)
            Spacer()
            if isImage { glassButton("square.and.arrow.up", label: "Share") { sharing = true }.disabled(url == nil) } // QuickLook a son propre partage
            glassButton("trash", label: "Remove from draft") { dismiss(); onRemove() }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
    }

    @ViewBuilder
    private func glassButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        let b = Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 40, height: 40)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        if #available(iOS 26.0, *) {
            b.glassEffect(.regular.interactive(), in: Circle())
        } else {
            b.background(.ultraThinMaterial, in: Circle())
        }
    }

    private func load() async {
        guard let u = await MobileAttachmentMedia.shared.localURL(asset, store: store) else { failed = true; return }
        url = u
        if isImage {
            image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let d = try? Data(contentsOf: u) else { return nil }
                return UIImage(data: d)?.preparingForDisplay()
            }.value
            if image == nil { failed = true }
        }
    }
}

/// Image zoomable (pincement, double toucher), par UIScrollView pour un zoom fluide.
struct MobileZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let sv = UIScrollView()
        sv.delegate = context.coordinator
        sv.minimumZoomScale = 1
        sv.maximumZoomScale = 5
        sv.showsVerticalScrollIndicator = false
        sv.showsHorizontalScrollIndicator = false
        sv.contentInsetAdjustmentBehavior = .never
        sv.backgroundColor = .clear
        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFit
        iv.isUserInteractionEnabled = true
        iv.accessibilityLabel = "Image"
        sv.addSubview(iv)
        context.coordinator.imageView = iv
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        tap.numberOfTapsRequired = 2
        sv.addGestureRecognizer(tap)
        return sv
    }

    func updateUIView(_ sv: UIScrollView, context: Context) {
        context.coordinator.imageView?.image = image
        DispatchQueue.main.async { context.coordinator.layout(sv) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        private var lastSize: CGSize = .zero

        func layout(_ sv: UIScrollView) {
            guard sv.bounds.size != lastSize, sv.zoomScale == 1 else { return }
            lastSize = sv.bounds.size
            imageView?.frame = sv.bounds
            sv.contentSize = sv.bounds.size
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            guard let sv = g.view as? UIScrollView else { return }
            if sv.zoomScale > 1.01 {
                sv.setZoomScale(1, animated: true)
            } else {
                let p = g.location(in: imageView)
                let s: CGFloat = 2.5
                let w = sv.bounds.width / s, h = sv.bounds.height / s
                sv.zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
            }
        }
    }
}

// MARK: - Plateau "Add to message"

struct MobileAttachmentTrayActions {
    var room: Int
    var onAssets: ([PHAsset]) -> Void
    var onCamera: () -> Void
    var onLibrary: () -> Void
    var onFiles: () -> Void
    var onPaste: () -> Void
    /// Menu du + (style Claude) : Connectors et Skills sous le séparateur.
    var onConnectors: (() -> Void)? = nil
    var onSkills: (() -> Void)? = nil
}

/// Bouton + / trombone qui ouvre le plateau. iPad : popover ancré au bouton. iPhone : l'hôte présente
/// la feuille basse (`mobileAttachmentTraySheet`) au niveau de l'écran, où les crans de hauteur s'appliquent.
struct MobileAttachButton<Label: View>: View {
    let actions: MobileAttachmentTrayActions
    @Binding var open: Bool
    @ViewBuilder let label: () -> Label
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        // Menu natif du + (style app Claude) : Camera, Photos, Files, puis Connectors et Skills sous
        // le séparateur. Verre Liquid Glass du système, ancré au bouton, sur iPhone comme sur iPad.
        Menu {
            Section {
                Button(action: actions.onCamera) { SwiftUI.Label("Camera", systemImage: "camera") }
                Button(action: actions.onLibrary) { SwiftUI.Label("Photos", systemImage: "photo.on.rectangle.angled") }
                Button(action: actions.onFiles) { SwiftUI.Label("Files", systemImage: "doc") }
                if MobileAttachmentIntake.pasteboardHasAttachment {
                    Button(action: actions.onPaste) { SwiftUI.Label("Paste", systemImage: "doc.on.clipboard") }
                }
            }
            .disabled(actions.room == 0)
            if actions.onConnectors != nil || actions.onSkills != nil {
                Section {
                    if let c = actions.onConnectors { Button(action: c) { SwiftUI.Label("Connectors", systemImage: "link") } }
                    if let sk = actions.onSkills { Button(action: sk) { SwiftUI.Label("Skills", systemImage: "wand.and.stars") } }
                }
            }
        } label: {
            label()
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .light), trigger: open) { _, on in on } // [motion]
        .accessibilityLabel("Add attachment")
    }
}

extension View {
    /// Feuille "Add to message" sur iPhone (verre Liquid Glass des feuilles basses sur iOS 26+).
    func mobileAttachmentTraySheet(isPresented: Binding<Bool>, compact: Bool, actions: MobileAttachmentTrayActions) -> some View {
        sheet(isPresented: Binding(get: { isPresented.wrappedValue && compact }, set: { isPresented.wrappedValue = $0 })) {
            // Crans choisis par le plateau lui-même (menu, puis grille Photos plus haute).
            MobileAttachmentTray(actions: actions, close: { isPresented.wrappedValue = false }, sheetDetents: true)
                .mobileZoomDestination(.attach) // [motion]
        }
    }
}

struct MobileAttachmentTray: View {
    let actions: MobileAttachmentTrayActions
    let close: () -> Void
    /// Feuille basse iPhone : le plateau fixe ses crans (menu compact, grille Photos moyenne ou grande).
    var sheetDetents = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selection: [PHAsset] = []
    @State private var appeared = false
    @State private var canPaste = MobileAttachmentIntake.pasteboardHasAttachment
    /// « Photos » ouvre la grille dans la feuille (plus de sélecteur système plein écran).
    @State private var showingPhotos = false
    @State private var detent: PresentationDetent = .height(MobileAttachmentTray.menuHeight)

    private var extraRows: Int { (actions.onConnectors == nil ? 0 : 1) + (actions.onSkills == nil ? 0 : 1) }
    static let menuHeight: CGFloat = 300
    private var menuDetent: PresentationDetent {
        .height((actions.room > 0 ? MobileAttachmentTray.menuHeight : 246) + CGFloat(extraRows) * 52)
    }

    private struct Tile: Identifiable {
        let id: String
        let symbol: String
        let action: () -> Void
    }

    private var tiles: [Tile] {
        var t = [Tile(id: "Camera", symbol: "camera.fill", action: actions.onCamera),
                 Tile(id: "Photos", symbol: "photo.on.rectangle.angled", action: actions.onLibrary),
                 Tile(id: "Files", symbol: "folder.fill", action: actions.onFiles)]
        if canPaste { t.append(Tile(id: "Paste", symbol: "doc.on.clipboard.fill", action: actions.onPaste)) }
        return t
    }

    var body: some View {
        Group {
            if showingPhotos {
                MobilePhotoGrid(limit: max(1, min(actions.room, 20)),
                                onBack: {
                                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { showingPhotos = false }
                                    detent = menuDetent
                                },
                                onAdd: { picked in
                                    close()
                                    actions.onAssets(picked)
                                })
                .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                menu.transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .frame(width: sizeClass == .regular ? 400 : nil, height: sizeClass == .regular && showingPhotos ? 520 : nil)
        .modifier(MobileTraySheetDetents(enabled: sheetDetents, detents: [menuDetent, .medium, .large], detent: $detent))
        .onAppear { detent = menuDetent }
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Add to message").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if !selection.isEmpty {
                    addButton.transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .frame(height: 36)
            .animation(.spring(response: 0.35, dampingFraction: 0.7), value: selection.isEmpty)
            if actions.room > 0 {
                MobileRecentPhotosStrip(selection: $selection, limit: min(actions.room, 20))
                    .frame(height: 96)
            } else {
                Text("The attachment limit has been reached.")
                    .font(.system(size: 13)).foregroundStyle(T3M.muted)
                    .frame(maxWidth: .infinity, minHeight: 60)
            }
            HStack(spacing: 10) {
                ForEach(Array(tiles.enumerated()), id: \.element.id) { i, tile in
                    tileButton(tile)
                        .scaleEffect(appeared ? 1 : 0.6)
                        .opacity(appeared ? 1 : 0)
                        .animation(.spring(response: 0.45, dampingFraction: 0.68).delay(0.05 + Double(i) * 0.045), value: appeared)
                }
            }
            .disabled(actions.room == 0)
            // Le reste dans la même feuille (ancien menu du + : Connectors, Skills).
            if extraRows > 0 {
                VStack(spacing: 0) {
                    if let c = actions.onConnectors { row("Connectors", symbol: "link", action: c) }
                    if actions.onConnectors != nil && actions.onSkills != nil {
                        Rectangle().fill(T3M.border).frame(height: 1).padding(.leading, 52)
                    }
                    if let sk = actions.onSkills { row("Skills", symbol: "wand.and.stars", action: sk) }
                }
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .opacity(appeared ? 1 : 0)
                .animation(.easeOut(duration: 0.25).delay(0.18), value: appeared)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 12)
        .frame(maxHeight: .infinity, alignment: .top)
        .onAppear { appeared = true }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
            withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) { canPaste = MobileAttachmentIntake.pasteboardHasAttachment }
        }
    }

    private func row(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            close()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { action() }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.system(size: 17, weight: .medium)).frame(width: 24)
                Text(title).font(.system(size: 16))
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.chevron)
            }
            .foregroundStyle(T3M.fg)
            .padding(.horizontal, 14)
            .frame(height: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var addButton: some View {
        let b = Button {
            let picked = selection
            close()
            actions.onAssets(picked)
        } label: {
            Text("Add \(selection.count)").font(.system(size: 15, weight: .semibold)).contentTransition(.numericText())
                .padding(.horizontal, 6)
        }
        .accessibilityLabel("Add \(selection.count) photo\(selection.count == 1 ? "" : "s")")
        if #available(iOS 26.0, *) {
            b.buttonStyle(.glassProminent)
        } else {
            b.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        }
    }

    @ViewBuilder
    private func tileButton(_ tile: Tile) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let b = Button {
            if tile.id == "Photos" {
                // Grille Photos dans la feuille, à hauteur du clavier (cran moyen).
                withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { showingPhotos = true }
                detent = .medium
                return
            }
            close()
            // La feuille système suivante ne s'ouvre qu'une fois le plateau refermé.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { tile.action() }
        } label: {
            VStack(spacing: 7) {
                Image(systemName: tile.symbol).font(.system(size: 21, weight: .medium))
                Text(tile.id).font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(T3M.fg)
            .frame(maxWidth: .infinity, minHeight: 74)
            .contentShape(shape)
        }
        .buttonStyle(MobileChipPressStyle())
        .accessibilityLabel(tile.id == "Camera" ? "Take Photo" : tile.id == "Photos" ? "Photo Library" : tile.id == "Files" ? "Choose Files" : "Paste")
        if #available(iOS 26.0, *) {
            b.glassEffect(.regular.interactive(), in: shape)
        } else {
            b.background(.thinMaterial, in: shape)
        }
    }
}

/// Crans de la feuille iPhone (sans effet dans le popover iPad).
private struct MobileTraySheetDetents: ViewModifier {
    let enabled: Bool
    let detents: Set<PresentationDetent>
    @Binding var detent: PresentationDetent
    func body(content: Content) -> some View {
        if enabled {
            content
                .presentationDetents(detents, selection: $detent)
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
        } else {
            content
        }
    }
}

// MARK: - Bande des photos récentes

/// Photos récentes de la photothèque (accès complet ou limité). Toucher sélectionne ou retire, avec
/// numéro d'ordre, ressort et retour haptique. Sans autorisation : invite à autoriser.
struct MobileRecentPhotosStrip: View {
    @Binding var selection: [PHAsset]
    let limit: Int
    @State private var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var assets: [PHAsset] = []
    @State private var thumbs: [String: UIImage] = [:]
    private static let side: CGFloat = 96

    var body: some View {
        Group {
            switch status {
            case .authorized, .limited:
                if assets.isEmpty {
                    placeholder(text: "No recent photos", action: nil)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 6) {
                            ForEach(assets, id: \.localIdentifier) { a in cell(a) }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            case .notDetermined:
                placeholder(text: "Show recent photos", action: { Task { await request() } })
            default:
                placeholder(text: "Photo access is off. Use Photos below.", action: nil)
            }
        }
        .sensoryFeedback(.selection, trigger: selection.count)
        .task { if status == .authorized || status == .limited { await fetch() } }
        .accessibilityLabel("Recent photos")
    }

    private func placeholder(text: String, action: (() -> Void)?) -> some View {
        Button { action?() } label: {
            HStack(spacing: 8) {
                Image(systemName: "photo.stack").font(.system(size: 18))
                Text(text).font(.system(size: 14, weight: .medium))
            }
            .foregroundStyle(action == nil ? T3M.muted : T3M.fg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
    }

    private func cell(_ a: PHAsset) -> some View {
        let index = selection.firstIndex(of: a)
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.65)) {
                if let index { selection.remove(at: index) } else if selection.count < limit { selection.append(a) }
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let t = thumbs[a.localIdentifier] {
                        Image(uiImage: t).resizable().scaledToFill()
                    } else {
                        Color.primary.opacity(0.08)
                    }
                }
                .frame(width: Self.side, height: Self.side)
                .clipped()
                .overlay(index != nil ? Color.black.opacity(0.18) : .clear)
                ZStack {
                    Circle().fill(index != nil ? T3M.primary : Color.black.opacity(0.25))
                    Circle().strokeBorder(Color.white, lineWidth: 1.5)
                    if let index { Text("\(index + 1)").font(.system(size: 12, weight: .bold)).foregroundStyle(.white) }
                }
                .frame(width: 22, height: 22)
                .scaleEffect(index != nil ? 1.12 : 1)
                .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .scaleEffect(index != nil ? 0.92 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(a.mediaType == .image ? "Photo" : "Item")
        .accessibilityAddTraits(index != nil ? .isSelected : [])
        .task(id: a.localIdentifier) { await thumb(a) }
    }

    private func request() async {
        let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { status = s }
        if s == .authorized || s == .limited { await fetch() }
    }

    private func fetch() async {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.fetchLimit = 40
        let r = PHAsset.fetchAssets(with: .image, options: opts)
        var list: [PHAsset] = []
        r.enumerateObjects { a, _, _ in list.append(a) }
        withAnimation(.easeOut(duration: 0.25)) { assets = list }
    }

    private func thumb(_ a: PHAsset) async {
        guard thumbs[a.localIdentifier] == nil else { return }
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat // un seul rappel
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = true
        let px = Self.side * 3
        let img: UIImage? = await withCheckedContinuation { c in
            PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: px, height: px), contentMode: .aspectFill, options: opts) { img, _ in
                c.resume(returning: img)
            }
        }
        if let img { thumbs[a.localIdentifier] = img }
    }
}

// MARK: - Grille Photos dans l'app

/// Sélecteur de photos de Fondation, dans la feuille "Add to message" (à hauteur du clavier, extensible),
/// au lieu du sélecteur système plein écran. Demande l'accès au premier usage ; la grille entre en cascade
/// dès que l'accès est donné. Accès limité : bandeau « Manage » (sélecteur système des photos partagées).
/// Accès refusé : renvoi vers Réglages.
struct MobilePhotoGrid: View {
    let limit: Int
    let onBack: () -> Void
    let onAdd: ([PHAsset]) -> Void
    @State private var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var assets: [PHAsset] = []
    @State private var thumbs: [String: UIImage] = [:]
    @State private var selection: [PHAsset] = []
    @State private var revealed = false
    @State private var justGranted = false
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: 3)

    var body: some View {
        VStack(spacing: 0) {
            header
            switch status {
            case .authorized, .limited:
                if status == .limited { limitedBanner }
                grid
            case .notDetermined:
                permissionCard
            default:
                deniedCard
            }
        }
        .sensoryFeedback(.selection, trigger: selection.count)
        .sensoryFeedback(.success, trigger: justGranted)
        .task { if status == .authorized || status == .limited { await fetch(animated: false) } }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")
            Text("Photos").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if !selection.isEmpty {
                Button { onAdd(selection) } label: {
                    Text("Add \(selection.count)").font(.system(size: 15, weight: .semibold))
                        .contentTransition(.numericText())
                        .foregroundStyle(T3M.onPrimary)
                        .padding(.horizontal, 16).frame(height: 36)
                        .background(T3M.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add \(selection.count) photo\(selection.count == 1 ? "" : "s")")
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .padding(.leading, 6).padding(.trailing, 16)
        .padding(.top, 14).padding(.bottom, 6)
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: selection.isEmpty)
    }

    private var grid: some View {
        ScrollView {
            if assets.isEmpty {
                Text("No photos").font(.system(size: 14)).foregroundStyle(T3M.muted)
                    .frame(maxWidth: .infinity).padding(.top, 60)
            }
            LazyVGrid(columns: columns, spacing: 3) {
                ForEach(Array(assets.enumerated()), id: \.element.localIdentifier) { i, a in
                    cell(a)
                        .scaleEffect(revealed ? 1 : 0.7)
                        .opacity(revealed ? 1 : 0)
                        .animation(.spring(response: 0.5, dampingFraction: 0.72).delay(min(Double(i), 18) * 0.025), value: revealed)
                }
            }
            .padding(.horizontal, 3)
        }
    }

    private func cell(_ a: PHAsset) -> some View {
        let index = selection.firstIndex(of: a)
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.65)) {
                if let index { selection.remove(at: index) } else if selection.count < limit { selection.append(a) }
            }
        } label: {
            Color.primary.opacity(0.08)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let t = thumbs[a.localIdentifier] { Image(uiImage: t).resizable().scaledToFill() }
                }
                .clipped()
                .overlay(index != nil ? Color.black.opacity(0.2) : .clear)
                .overlay(alignment: .topTrailing) {
                    ZStack {
                        Circle().fill(index != nil ? T3M.primary : Color.black.opacity(0.25))
                        Circle().strokeBorder(Color.white, lineWidth: 1.5)
                        if let index { Text("\(index + 1)").font(.system(size: 12, weight: .bold)).foregroundStyle(T3M.onPrimary) }
                    }
                    .frame(width: 24, height: 24)
                    .scaleEffect(index != nil ? 1.1 : 1)
                    .padding(6)
                }
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .scaleEffect(index != nil ? 0.94 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Photo")
        .accessibilityAddTraits(index != nil ? .isSelected : [])
        .task(id: a.localIdentifier) { await thumb(a) }
    }

    private var limitedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.badge.checkmark").font(.system(size: 16)).foregroundStyle(T3M.muted)
            Text("You shared only some photos with Fondation.")
                .font(.system(size: 13)).foregroundStyle(T3M.muted)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Manage") { manageLimited() }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(T3M.primary)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private var permissionCard: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 8)
            Image(systemName: "photo.stack.fill")
                .font(.system(size: 44)).foregroundStyle(T3M.primary)
                .symbolEffect(.bounce, options: .repeat(1), value: status)
            Text("Attach photos from your library").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
            Text("Fondation shows your recent photos here, so you can add them without leaving the chat.")
                .font(.system(size: 14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button { Task { await request() } } label: {
                Text("Allow Access").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.onPrimary)
                    .frame(maxWidth: 260, minHeight: 48)
                    .background(T3M.primary, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }

    private var deniedCard: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 8)
            Image(systemName: "photo.badge.exclamationmark").font(.system(size: 40)).foregroundStyle(T3M.muted)
            Text("Photo access is off").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
            Text("Turn on Photos access for Fondation in Settings to attach photos.")
                .font(.system(size: 14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(T3M.primary)
            .frame(minHeight: 44)
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func request() async {
        let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { status = s }
        if s == .authorized || s == .limited {
            justGranted.toggle()
            await fetch(animated: true)
        }
    }

    private func manageLimited() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard var top = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else { return }
        while let p = top.presentedViewController { top = p }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top) { _ in
            Task { @MainActor in await fetch(animated: true) }
        }
    }

    private func fetch(animated: Bool) async {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.fetchLimit = 300
        let r = PHAsset.fetchAssets(with: .image, options: opts)
        var list: [PHAsset] = []
        r.enumerateObjects { a, _, _ in list.append(a) }
        assets = list
        selection.removeAll { a in !list.contains(a) }
        if animated {
            revealed = false
            try? await Task.sleep(for: .milliseconds(60))
        }
        revealed = true
    }

    private func thumb(_ a: PHAsset) async {
        guard thumbs[a.localIdentifier] == nil else { return }
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = true
        let px: CGFloat = 130 * 3
        let img: UIImage? = await withCheckedContinuation { c in
            PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: px, height: px), contentMode: .aspectFill, options: opts) { img, _ in
                c.resume(returning: img)
            }
        }
        if let img { thumbs[a.localIdentifier] = img }
    }
}

// MARK: - Glisser-déposer et collage

/// Zone de dépôt animée sur le composer ; colle aussi images et fichiers (iOS 27, commande Coller).
struct MobileAttachmentDropZone: ViewModifier {
    let cornerRadius: CGFloat
    let onItems: ([NSItemProvider]) -> Void
    @State private var targeted = false

    static let types: [UTType] = [.image, .movie, .audio, .pdf, .fileURL, .archive, .spreadsheet, .presentation, .json, .data]

    func body(content: Content) -> some View {
        content
            .scaleEffect(targeted ? 1.025 : 1)
            .overlay {
                if targeted {
                    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    ZStack {
                        shape.fill(Color.accentColor.opacity(0.16))
                        shape.strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                        Label("Drop to attach", systemImage: "paperclip")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: targeted)
            .sensoryFeedback(.selection, trigger: targeted)
            .onDrop(of: Self.types, isTargeted: $targeted) { providers in
                onItems(providers)
                return true
            }
            .modifier(MobileAttachmentPasteCommand(onItems: onItems))
    }
}

/// Collage d'images et de fichiers dans le composer (iOS 27 : destination de collage).
private struct MobileAttachmentPasteCommand: ViewModifier {
    let onItems: ([NSItemProvider]) -> Void
    func body(content: Content) -> some View {
        // The iOS 27 SDK (Xcode 27, Swift 6.4) is needed to build this; older SDKs skip it.
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            content.pasteDestination(for: MobilePastedAttachment.self) { pasted in
                onItems(pasted.map(\.provider))
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Élément collé : ramené à un NSItemProvider pour suivre le même chemin que le dépôt.
struct MobilePastedAttachment: Transferable {
    let provider: NSItemProvider

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .image) { data in
            MobilePastedAttachment(provider: NSItemProvider(item: data as NSData, typeIdentifier: UTType.png.identifier))
        }
        FileRepresentation(importedContentType: .pdf) { received in try copy(received.file) }
        FileRepresentation(importedContentType: .archive) { received in try copy(received.file) }
        FileRepresentation(importedContentType: .movie) { received in try copy(received.file) }
    }

    private static func copy(_ url: URL) throws -> MobilePastedAttachment {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fondation-paste/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: dest)
        let p = NSItemProvider(contentsOf: dest) ?? NSItemProvider()
        p.suggestedName = url.lastPathComponent
        return MobilePastedAttachment(provider: p)
    }
}

extension View {
    func mobileAttachmentDrop(cornerRadius: CGFloat, onItems: @escaping ([NSItemProvider]) -> Void) -> some View {
        modifier(MobileAttachmentDropZone(cornerRadius: cornerRadius, onItems: onItems))
    }
}
