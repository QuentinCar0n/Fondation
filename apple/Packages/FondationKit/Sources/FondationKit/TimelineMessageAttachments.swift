import SwiftUI
import QuickLook
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

// Pièces jointes d'un message utilisateur dans la timeline :
// images en vignettes "Preview <name>", autres fichiers en lignes nom (Preview) + "Download <name>".

private struct TimelineAssetLoaderKey: EnvironmentKey {
    static let defaultValue: (@MainActor (AssetRef) async -> URL?)? = nil
}
public extension EnvironmentValues {
    /// Télécharge une pièce jointe du daemon dans un fichier local (aperçu, téléchargement).
    var timelineAssetLoader: (@MainActor (AssetRef) async -> URL?)? {
        get { self[TimelineAssetLoaderKey.self] }
        set { self[TimelineAssetLoaderKey.self] = newValue }
    }
}

struct TimelineMessageAttachments: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineAssetLoader) private var loader
    let attachments: [AssetRef]
    /// The side of the message.
    var alignment: HorizontalAlignment = .trailing
    #if os(iOS)
    @Environment(\.timelineStore) private var store
    @State private var previewURL: URL?
    #endif
    @State private var downloaded: Set<String> = []
    /// Alerte "Could not open attachment" quand le fichier n'arrive pas.
    @State private var openFailed = false
    #if os(iOS)
    /// Images du message en plein écran (#25) : zoom depuis la vignette touchée, et retour.
    @State private var viewer: TimelineImageViewerTarget?
    @Namespace private var zoom
    #endif

    private func isImage(_ a: AssetRef) -> Bool { a.mime.hasPrefix("image/") }

    /// "Open <name>" (images et fichiers) ; le Mac garde "Preview <name>" (web).
    #if os(iOS)
    static let openVerb = "Open"
    #else
    static let openVerb = "Preview"
    #endif

    /// Valeur "<TYPE>, <taille>" (PDF, extension en majuscules, sinon File).
    static func fileValue(_ a: AssetRef) -> String {
        let ext = (a.filename as NSString).pathExtension
        let type = a.mime == "application/pdf" ? "PDF" : (ext.isEmpty || ext.count > 8 ? "File" : ext.uppercased())
        return "\(type), \(ByteCountFormatter.string(fromByteCount: Int64(a.sizeBytes), countStyle: .file))"
    }

    /// Mac : "Image attachment, <name>, <size>" ; iPhone : "Open <name>".
    static func imageLabel(_ a: AssetRef) -> String {
        #if os(macOS)
        "Image attachment, \(a.filename), \(ByteCountFormatter.string(fromByteCount: Int64(a.sizeBytes), countStyle: .file))"
        #else
        "\(openVerb) \(a.filename)"
        #endif
    }

    /// Mac : "File attachment, <name>, <size>" ; iPhone : verbe + nom, type et taille en valeur.
    static func fileLabel(_ a: AssetRef) -> String {
        #if os(macOS)
        "File attachment, \(a.filename), \(ByteCountFormatter.string(fromByteCount: Int64(a.sizeBytes), countStyle: .file))"
        #else
        "\(openVerb) \(a.filename)"
        #endif
    }

    var body: some View {
        VStack(alignment: alignment, spacing: 6) {
            let pieces = SentPiece.all(attachments)
            let images = pieces.filter { isImage($0.asset) }
            if !images.isEmpty {
                SentImagesLayout(alignment: alignment) {
                    ForEach(images) { piece in
                        let a = piece.asset
                        Button { open(piece, among: images) } label: {
                            TimelineAttachmentThumb(attachment: a) { arrived(piece, $0) }
                        }
                        .buttonStyle(.plain)
                        #if os(iOS)
                        .imageZoomSource(piece.id, in: zoom, cornerRadius: 12)
                        #else
                        .quickLookZoomSource(zoomID + piece.id)
                        #endif
                        .help(a.filename)
                        .accessibilityLabel(Self.imageLabel(a))
                        .accessibilityHint("\(Self.openVerb) \(a.filename)")
                    }
                }
            }
            ForEach(pieces.filter { !isImage($0.asset) }) { piece in
                let a = piece.asset
                HStack(spacing: 6) {
                    // Carte de document : pastille teintée du type (PDF, code, archive...), nom, type et taille.
                    let kind = AttachmentKind.of(a)
                    Image(systemName: kind.symbol)
                        .glyphFont(13, weight: .semibold)
                        .foregroundStyle(kind.tint)
                        .frame(width: 30, height: 30)
                        .background(kind.tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Button { Task { await preview(a) } } label: {
                        Text(a.filename)
                            .textFont(12)
                            .textLines(1, large: 3)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(a.mime.hasPrefix("video/") ? "Play \(a.filename)" : Self.fileLabel(a))
                    .accessibilityValue(Self.fileValue(a))
                    Text("\(AttachmentKind.badge(filename: a.filename, mime: a.mime)) · \(ByteCountFormatter.string(fromByteCount: Int64(a.sizeBytes), countStyle: .file))")
                        .textFont(11)
                        .foregroundStyle(.secondary)
                    Button { Task { await download(a) } } label: {
                        Image(systemName: downloaded.contains(a.hashBlake3) ? "checkmark" : "arrow.down.to.line")
                            .textFont(11)
                            .frame(minWidth: 20, minHeight: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help(downloaded.contains(a.hashBlake3) ? "Downloaded" : "Download")
                    .accessibilityLabel(downloaded.contains(a.hashBlake3) ? "Downloaded \(a.filename)" : "Download \(a.filename)")
                }
                .padding(.leading, 6)
                .padding(.trailing, 8)
                .padding(.vertical, 6)
                .background(FondationPalette.surfaceCard(scheme))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        #if os(iOS)
        .quickLookPreview($previewURL)
        .fullScreenCover(item: $viewer) { v in
            ImageZoomCover(v.thumbnail, in: zoom, onClosed: { viewer = nil }) { close in
                MarkdownImageViewer(entries: v.pages.map { (alt: $0.name, source: $0.source) }, index: v.index, host: nil,
                                    onPage: { viewer?.shown = $0 }) { close(true) }
            }
        }
        #endif
        .alert("Could not open attachment", isPresented: $openFailed) {
            Button("OK", role: .cancel) {}
        } message: { Text("The attachment is unavailable.") }
    }

    #if os(macOS)
    /// This message's own thumbnail: the same image can be in several messages.
    @State private var zoomID = UUID().uuidString
    #endif

    /// Image du message : visionneuse plein écran sur l'iPhone (glisser entre les images), Quick Look sur le Mac,
    /// ouverts tous deux depuis la vignette touchée.
    private func open(_ piece: SentPiece, among images: [SentPiece]) {
        #if os(iOS)
        guard viewer == nil else { return }
        let pages = SentPage.all(images, file: { AttachmentFiles.ready($0) }, address: { store?.assetURL(hash: $0.hashBlake3) })
        guard let index = pages.firstIndex(where: { $0.id == piece.id }) else { openFailed = true; return }
        withImageZoom { viewer = TimelineImageViewerTarget(pages: pages, index: index, shown: index) }
        #else
        Task { await preview(piece.asset, from: zoomID + piece.id) }
        #endif
    }

    /// A file came while the viewer is open: its page goes on from the file, which has its name.
    private func arrived(_ piece: SentPiece, _ file: URL) {
        #if os(iOS)
        guard let i = viewer?.pages.firstIndex(where: { $0.id == piece.id }) else { return }
        viewer?.pages[i].source = .local(file)
        #endif
    }

    private func preview(_ a: AssetRef, from thumbnail: String = "") async {
        guard let url = await AttachmentFiles.file(a, loader: loader) else { openFailed = true; return }
        #if os(iOS)
        previewURL = url
        #else
        QuickLookZoom.shared.show(url, from: thumbnail)
        #endif
    }

    /// "Download" : copie dans le dossier Téléchargements (sur iOS, celui de l'app).
    private func download(_ a: AssetRef) async {
        guard let src = await AttachmentFiles.file(a, loader: loader) else { openFailed = true; return }
        let fm = FileManager.default
        // FONDATION_DOWNLOAD_DIR : dossier de destination pour les tests.
        let forced = ProcessInfo.processInfo.environment["FONDATION_DOWNLOAD_DIR"].map { URL(fileURLWithPath: $0) }
        guard let dir = forced ?? fm.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = (a.filename as NSString).deletingPathExtension
        let ext = (a.filename as NSString).pathExtension
        var dest = dir.appendingPathComponent(a.filename)
        var n = 1
        while fm.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        if (try? fm.copyItem(at: src, to: dest)) != nil { downloaded.insert(a.hashBlake3) }
    }
}

#if os(iOS)
private struct TimelineImageViewerTarget: Identifiable {
    let id = UUID()
    var pages: [SentPage]
    let index: Int
    /// The page on screen: it closes into its own thumbnail.
    var shown: Int
    var thumbnail: String { pages.indices.contains(shown) ? pages[shown].id : "" }
}
#endif

private struct TimelineAttachmentThumb: View {
    @Environment(\.timelineAssetLoader) private var loader
    let attachment: AssetRef
    /// The file on this device, once loaded.
    let onFile: (URL) -> Void

    var body: some View {
        AttachmentThumb(attachment, loader: loader, symbol: true, onFile: onFile)
            .frame(width: SentImagesLayout.side, height: SentImagesLayout.side)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.secondary.opacity(0.3)))
    }
}

/// The image of an attachment. It fills the place it is given. The file comes from this device, else from the host
/// through its own connection: `AsyncImage` sends no token, and its image stays grey on a phone paired with a link.
public struct AttachmentThumb: View {
    private let attachment: AssetRef
    private let loader: (@MainActor (AssetRef) async -> URL?)?
    private let symbol: Bool
    private let onFile: (URL) -> Void
    @State private var image: MarkdownDecodedImage?

    /// `symbol`: a small picture while the image is on its way, in a place that is large enough.
    /// `onFile`: the file on this device, once it is there.
    public init(_ attachment: AssetRef, loader: (@MainActor (AssetRef) async -> URL?)?, symbol: Bool = false,
                onFile: @escaping (URL) -> Void = { _ in }) {
        self.attachment = attachment
        self.loader = loader
        self.symbol = symbol
        self.onFile = onFile
        // Already decoded: it is there in the first frame, without a placeholder or a fade.
        _image = State(initialValue: AttachmentThumbs.cached(attachment))
    }

    public var body: some View {
        // The place decides the size, whatever the shape of the image.
        Color.clear
            .overlay {
                if let image {
                    Image(decorative: image.cgImage, scale: 1).resizable().scaledToFill().transition(.opacity)
                } else {
                    Color.secondary.opacity(0.12)
                        .overlay { if symbol { Image(systemName: "photo").foregroundStyle(.secondary) } }
                }
            }
            .clipped()
            // A tall image fills more than its square: without this it takes the taps of the lines around it.
            .contentShape(Rectangle())
            .animation(FMotion.fade, value: image == nil)
            .task(id: attachment.hashBlake3) {
                guard image == nil, let file = await AttachmentFiles.file(attachment, loader: loader) else { return }
                onFile(file)
                image = await AttachmentThumbs.load(attachment, from: file)
            }
    }
}
