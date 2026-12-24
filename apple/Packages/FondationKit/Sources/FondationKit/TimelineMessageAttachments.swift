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
    /// Files of the images already on this device, by hash.
    @State private var files: [String: URL] = [:]
    #if os(iOS)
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
        VStack(alignment: .trailing, spacing: 6) {
            let images = attachments.filter(isImage)
            if !images.isEmpty {
                HStack(spacing: 6) {
                    ForEach(images, id: \.hashBlake3) { a in
                        Button { Task { await open(a, among: images) } } label: {
                            TimelineAttachmentThumb(attachment: a) { files[a.hashBlake3] = $0 }
                        }
                        .buttonStyle(.plain)
                        #if os(iOS)
                        .matchedTransitionSource(id: a.hashBlake3, in: zoom) { $0.clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous)) }
                        #else
                        .quickLookZoomSource(zoomSource(a))
                        #endif
                        .help(a.filename)
                        .accessibilityLabel(Self.imageLabel(a))
                        .accessibilityHint("\(Self.openVerb) \(a.filename)")
                    }
                }
            }
            ForEach(attachments.filter { !isImage($0) }, id: \.hashBlake3) { a in
                HStack(spacing: 6) {
                    // Carte de document : pastille teintée du type (PDF, code, archive...), nom, type et taille.
                    let kind = AttachmentKind.of(a)
                    Image(systemName: kind.symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(kind.tint)
                        .frame(width: 30, height: 30)
                        .background(kind.tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Button { Task { await preview(a) } } label: {
                        Text(a.filename)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(a.mime.hasPrefix("video/") ? "Play \(a.filename)" : Self.fileLabel(a))
                    .accessibilityValue(Self.fileValue(a))
                    Text("\(AttachmentKind.badge(filename: a.filename, mime: a.mime)) · \(ByteCountFormatter.string(fromByteCount: Int64(a.sizeBytes), countStyle: .file))")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Button { Task { await download(a) } } label: {
                        Image(systemName: downloaded.contains(a.hashBlake3) ? "checkmark" : "arrow.down.to.line")
                            .font(.system(size: 11))
                            .frame(width: 20, height: 20)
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
            MarkdownImageViewer(entries: v.entries, index: v.index, host: nil) { viewer = nil }
                .imageZoomDestination(v.sourceID, in: zoom)
        }
        .alert("Could not open attachment", isPresented: $openFailed) {
            Button("OK", role: .cancel) {}
        } message: { Text("The attachment is unavailable.") }
        #endif
    }

    #if os(macOS)
    /// This message's own thumbnail: the same image can be in several messages.
    @State private var zoomID = UUID().uuidString
    private func zoomSource(_ a: AssetRef) -> String { zoomID + a.hashBlake3 }
    #endif

    /// Image du message : visionneuse plein écran sur l'iPhone (glisser entre les images), Quick Look sur le Mac,
    /// ouverts tous deux depuis la vignette touchée.
    private func open(_ a: AssetRef, among images: [AssetRef]) async {
        #if os(iOS)
        guard viewer == nil, let loader else { return }
        // The thumbnails already brought the files here: the viewer opens at once.
        let loads = images.map { img in
            Task {
                if let here = files[img.hashBlake3], FileManager.default.fileExists(atPath: here.path) { return here as URL? }
                return await loader(img)
            }
        }
        var entries: [(alt: String, source: MarkdownMediaSource)] = []
        var index: Int?
        for (img, load) in zip(images, loads) {
            guard let u = await load.value else { continue }
            if img.hashBlake3 == a.hashBlake3 { index = entries.count }
            entries.append((alt: img.filename, source: .local(u)))
        }
        guard let index else { openFailed = true; return }
        viewer = TimelineImageViewerTarget(sourceID: a.hashBlake3, entries: entries, index: index)
        #else
        await preview(a)
        #endif
    }

    private func preview(_ a: AssetRef) async {
        guard let loader else { return }
        guard let url = await loader(a) else { openFailed = true; return }
        #if os(iOS)
        previewURL = url
        #else
        QuickLookZoom.shared.show(url, from: zoomSource(a))
        #endif
    }

    /// "Download" : copie dans le dossier Téléchargements (sur iOS, celui de l'app).
    private func download(_ a: AssetRef) async {
        guard let loader, let src = await loader(a) else { return }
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
    let sourceID: String
    let entries: [(alt: String, source: MarkdownMediaSource)]
    let index: Int
    var id: String { sourceID }
}
#endif

private struct TimelineAttachmentThumb: View {
    @Environment(\.timelineAssetLoader) private var loader
    let attachment: AssetRef
    /// The file on this device, once loaded.
    let onFile: (URL) -> Void
    #if canImport(AppKit)
    @State private var image: NSImage?
    #else
    @State private var image: UIImage?
    #endif

    var body: some View {
        ZStack {
            if let image {
                #if canImport(AppKit)
                Image(nsImage: image).resizable().scaledToFill()
                #else
                Image(uiImage: image).resizable().scaledToFill()
                #endif
            } else {
                Color.secondary.opacity(0.12)
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.secondary.opacity(0.3)))
        .task(id: attachment.hashBlake3) {
            guard let loader, let url = await loader(attachment) else { return }
            onFile(url)
            #if canImport(AppKit)
            guard let data = try? Data(contentsOf: url) else { return }
            image = NSImage(data: data)
            #else
            // Lecture, décodage et réduction à la taille de la vignette hors du thread principal (perf du fil iOS).
            image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let data = try? Data(contentsOf: url), let full = UIImage(data: data) else { return nil }
                return full.preparingThumbnail(of: CGSize(width: 192, height: 192)) ?? full.preparingForDisplay() ?? full
            }.value
            #endif
        }
    }
}
