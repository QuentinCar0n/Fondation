import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Image Markdown d'un message :
/// - un fichier de l'hôte (chemin absolu, `~`, `file://`, relatif au dossier du fil) passe par le démon
///   (`/api/media`, copie à la taille de l'écran) quand l'appareil ne peut pas le lire lui-même ;
/// - cadre aux vraies proportions dès la première image (taille lue sur l'hôte), reflet discret pendant le
///   chargement, fondu à l'arrivée ; en cas d'échec, tuile compacte avec Retry et Open on Mac ;
/// - libellé d'accessibilité = texte alternatif, sinon "Markdown image", indice "Touch and hold for media actions" ;
/// - appui : plein écran ; appui long : actions média (Copy URL, Save image, Share) ; légende = texte alternatif.
public struct MarkdownImageBlock: View {
    let alt: String
    let url: String
    @Environment(\.markdownMediaGallery) private var gallery
    @Environment(\.timelineStore) private var store
    @State private var zoomed = false
    #if canImport(UIKit)
    @State private var uiImage: UIImage?
    #endif
    #if os(iOS)
    /// Zoom de l'image vers le plein écran, et retour (#25).
    @Namespace private var zoom
    #endif

    static let maxWidth: CGFloat = 420

    public init(alt: String, url: String) {
        self.alt = alt
        self.url = url
    }

    /// `![alt](url)` seul sur la ligne, sinon nil (une image au milieu d'un paragraphe reste du texte).
    static func parse(_ line: String) -> (alt: String, url: String)? {
        guard line.hasPrefix("!["), line.hasSuffix(")"),
              let close = line.range(of: "](") else { return nil }
        let alt = String(line[line.index(line.startIndex, offsetBy: 2)..<close.lowerBound])
        var target = String(line[close.upperBound..<line.index(before: line.endIndex)]).trimmingCharacters(in: .whitespaces)
        // `![a](url "titre")` : le titre est ignoré.
        if let space = target.firstIndex(of: " ") { target = String(target[..<space]) }
        guard !target.isEmpty, !alt.contains("]") else { return nil }
        return (alt, target)
    }

    private var resolvedURL: URL? { MarkdownMediaURL.resolve(url) }

    /// Le démon du fil affiché : il sert les images de l'hôte que l'appareil ne peut pas lire.
    private var mediaHost: MarkdownMediaHost? {
        store.map { MarkdownMediaHost(baseURL: $0.baseURL, threadId: $0.selectedThreadId) }
    }

    private var source: MarkdownMediaSource? { MarkdownMediaSource.of(url) }

    /// Adresse des actions média : le chemin cité pour un fichier (de l'appareil ou de l'hôte).
    private var actionURL: URL? {
        switch source {
        case .host(let path): URL(fileURLWithPath: path)
        case .local(let u), .web(let u): u
        case nil: resolvedURL
        }
    }

    private var label: String { alt.isEmpty ? "Markdown image" : alt }
    /// Mac : "<name>, zoomable image" ; iPhone : le nom seul.
    private var zoomLabel: String {
        #if os(macOS)
        "\(label), zoomable image"
        #else
        label
        #endif
    }

    /// [threads-B2] Audio et documents : pas de légende sous la carte.
    private var isB2Media: Bool {
        #if os(iOS)
        guard let u = resolvedURL ?? URL(string: url) else { return false }
        return MarkdownB2MediaKind.of(u) != nil
        #else
        return false
        #endif
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content
            if !alt.isEmpty && !isB2Media {
                Text(alt).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        #if os(iOS)
        // Plein écran : glisser entre les images du message, pincer pour zoomer, Save et Share.
        .fullScreenCover(isPresented: $zoomed) {
            let urls = gallery.isEmpty ? [url] : gallery
            let entries = urls.compactMap { u in MarkdownMediaSource.of(u).map { (alt: u == url ? alt : "", source: $0) } }
            let at = urls.compactMap { MarkdownMediaSource.of($0) != nil ? $0 : nil }.firstIndex(of: url) ?? 0
            MarkdownImageViewer(entries: entries, index: at, host: mediaHost) { zoomed = false }
                .imageZoomDestination(url, in: zoom)
        }
        #else
        // Previous / Next media dans les images du message, Draw on image, Add to chat.
        .sheet(isPresented: $zoomed) {
            ExpandedMediaView(urls: gallery.isEmpty ? [url] : gallery, index: gallery.firstIndex(of: url) ?? 0, alt: alt,
                              host: mediaHost) { zoomed = false }
                .frame(minWidth: 720, minHeight: 520)
        }
        #endif
    }

    @ViewBuilder private var content: some View {
        #if os(iOS)
        if let u = resolvedURL, MarkdownMediaURL.isVideo(u) {
            MarkdownVideoPreview(url: u, label: alt.isEmpty ? "Markdown video" : alt) { mediaActions(u) }
        } else if let u = resolvedURL, MarkdownB2MediaKind.of(u) == .audio {
            MarkdownAudioPreview(url: u, alt: alt) // [threads-B2] ThreadInlineFilePreview
        } else if let u = resolvedURL ?? URL(string: url), MarkdownB2MediaKind.of(u) == .file {
            MarkdownFileMediaLink(url: u, alt: alt) // [threads-B2] « Open <name> »
        } else { imageContent }
        #else
        imageContent
        #endif
    }

    @ViewBuilder private var imageContent: some View {
        if let source {
            MarkdownImageTile(source: source, host: mediaHost, label: zoomLabel, onLoaded: remember) { zoomed = true }
                .id(source)
                #if os(iOS)
                .matchedTransitionSource(id: url, in: zoom) { $0.clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous)) }
                #endif
                .help("Click to zoom in or return to fit. Pinch or Ctrl+scroll to zoom, scroll or drag to pan. Use Enter to toggle zoom, plus or minus to zoom, and 0 to fit.")
                .accessibilityHint("Touch and hold for media actions")
                .contextMenu { if let u = actionURL { mediaActions(u) } }
        } else {
            placeholder { Text("Image unavailable").font(.system(size: 12)).foregroundStyle(.secondary) }
        }
    }

    private func placeholder<V: View>(@ViewBuilder _ inner: () -> V) -> some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(Color.secondary.opacity(0.12))
            .frame(maxWidth: Self.maxWidth)
            .frame(height: 56)
            .overlay(inner().multilineTextAlignment(.center).padding(.horizontal, 12))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits([.isButton, .isImage])
            .accessibilityLabel(label)
    }

    /// Garde l'image décodée pour Save, Share et Add to chat.
    private func remember(_ img: MarkdownDecodedImage) {
        #if canImport(UIKit)
        if uiImage == nil { uiImage = UIImage(cgImage: img.cgImage) }
        #endif
    }

    @ViewBuilder private func mediaActions(_ u: URL) -> some View {
        #if os(macOS)
        // Menu média (MediaActions) : Copy full path, Copy relative path / Copy URL, Open in file viewer,
        // Save image, Copy image.
        ForEach(FileLinkCommands.mediaMenu(for: u, isVideo: MarkdownMediaURL.isVideo(u)), id: \.title) { item in
            Button(item.title) { FileLinkCommands.post(item.command, path: u.isFileURL ? u.path : u.absoluteString) }
        }
        #endif
        #if os(iOS)
        // iOS useMediaActions (state/mediaActions.ts) : Copy full path / Copy relative path / Open in file
        // viewer pour un fichier, Copy URL pour une adresse, puis Save image (photothèque) et Share.
        let path = u.isFileURL ? u.path : u.absoluteString
        // mediaActions.ts:218 : « Add to chat » en tête, joint l'image au composer du fil.
        let onDevice = u.isFileURL && FileManager.default.fileExists(atPath: u.path)
        Button("Add to chat") {
            if onDevice { FileLinkCommands.post(.addToChat, path: u.path) }
            else if let data = uiImage?.pngData() {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("image-\(UUID().uuidString.prefix(8)).png")
                if (try? data.write(to: file)) != nil { FileLinkCommands.post(.addToChat, path: file.path) }
            }
        }
        .disabled(MediaBusy.shared.job(u) != nil || (uiImage == nil && !onDevice))
        if u.isFileURL {
            Button("Copy full path") { FileLinkCommands.post(.copyFullPath, path: path) }
            Button("Copy relative path") { FileLinkCommands.post(.copyRelativePath, path: path) }
            Button("Open in file viewer") { FileLinkCommands.post(.openInFileViewer, path: path) }
        } else {
            Button("Copy URL") { UIPasteboard.general.string = u.absoluteString }
        }
        // mediaActions.ts : busy = "save-to-library" | "share" ; titres "Saving video…", "Saving image…",
        // "Opening share sheet…" ; toutes les actions média désactivées pendant le travail.
        let video = MarkdownMediaURL.isVideo(u)
        let job = MediaBusy.shared.job(u)
        Button(job == .saveToLibrary ? (video ? "Saving video…" : "Saving image…") : (video ? "Save video" : "Save image")) {
            MediaBusy.shared.saveToLibrary(u, isVideo: video, image: uiImage)
        }
        .disabled(job != nil || (uiImage == nil && !video))
        Button(job == .share ? "Opening share sheet…" : "Share") {
            MediaBusy.shared.share(u, data: onDevice || !u.isFileURL ? nil : uiImage?.pngData(),
                                   name: onDevice ? nil : ((u.lastPathComponent as NSString).deletingPathExtension + ".png"))
        }
            .disabled(job != nil)
        #elseif canImport(UIKit)
        Button { if let ui = uiImage { UIPasteboard.general.image = ui } } label: {
            Label("Copy image", systemImage: "doc.on.doc")
        }
        .disabled(uiImage == nil)
        #endif
    }
}
