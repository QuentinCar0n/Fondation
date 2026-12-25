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
    /// iPhone and iPad: full screen. Mac: the sheet to draw on the image.
    @State private var zoomed = false
    /// Two messages can cite the same video: only the one that was tapped plays.
    @State private var card = UUID().uuidString
    #if canImport(UIKit)
    @State private var uiImage: UIImage?
    #endif
    #if os(iOS)
    /// L'image à l'écran : elle retourne à sa place (#25).
    @State private var page: String?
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
        case .media, nil: resolvedURL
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

    #if os(iOS)
    /// Un document cité : un lien, sans légende.
    private var document: URL? {
        guard let u = resolvedURL ?? URL(string: url), MarkdownFileMediaLink.opens(u) else { return nil }
        return u
    }
    #endif

    public var body: some View {
        if let file = source.flatMap({ MediaFile.cited($0, name: alt) }) {
            // Un son ou une vidéo : la même carte que ceux qu'un agent envoie (#29).
            MediaCards(files: [file], name: nil, id: card)
        } else {
            #if os(iOS)
            if let document { MarkdownFileMediaLink(url: document, alt: alt) } else { picture } // [threads-B2] « Open <name> »
            #else
            picture
            #endif
        }
    }

    /// Images of the message, this one among them. Its videos and its sounds have their own cards.
    private var pictures: [(alt: String, url: String, source: MarkdownMediaSource)] {
        var all = gallery.entries
        if !all.contains(where: { $0.url == url }) { all = [.init(alt: alt, url: url)] }
        return all.compactMap { entry in
            guard let source = MarkdownMediaSource.of(entry.url), MediaFile.cited(source, name: "") == nil else { return nil }
            return (entry.alt, entry.url, source)
        }
    }

    private var picture: some View {
        VStack(alignment: .leading, spacing: 6) {
            imageContent
            if !alt.isEmpty {
                Text(alt).textFont(12).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        #if os(iOS)
        // Plein écran : glisser entre les images du message, pincer pour zoomer, Save et Share.
        .fullScreenCover(isPresented: $zoomed) {
            let all = pictures
            ImageZoomCover(page ?? url, in: message, onClosed: { zoomed = false }) { close in
                MarkdownImageViewer(entries: all.map { (alt: $0.alt, source: $0.source) }, index: all.firstIndex { $0.url == url } ?? 0,
                                    host: mediaHost, onPage: { page = all[$0].url }) { close(true) }
            }
        }
        #else
        .sheet(isPresented: $zoomed) {
            ExpandedMediaView(urls: [url], index: 0, alt: alt, host: mediaHost, drawing: true) { zoomed = false }
                .frame(minWidth: 720, minHeight: 520)
        }
        #endif
    }

    /// The images of one message find each other's place.
    private var message: String { gallery.message.map { "\($0)" } ?? card }

    #if os(macOS)
    /// The place of an image of this message, for the panel that grows out of it and closes into it (#25).
    private func place(_ url: String) -> String { "\(message)|\(url)" }

    private func open() {
        let all = pictures, host = mediaHost
        QuickLookZoom.shared.show(all.map { entry in
            QuickLookPicture(title: entry.alt.isEmpty ? entry.source.fileName : entry.alt, source: place(entry.url), here: nil) {
                try await MediaExport.file(entry.source, host: host)
            }
        }, at: all.firstIndex { $0.url == url } ?? 0)
    }

    /// The image joins the next message.
    private func addToChat(_ source: MarkdownMediaSource) {
        let host = mediaHost
        Task {
            do { FileLinkCommands.post(.addToChat, path: try await MediaExport.file(source, host: host).path) }
            catch { MediaExport.say("Could not add image", error) }
        }
    }
    #endif

    @ViewBuilder private var imageContent: some View {
        if let source {
            #if os(iOS)
            MarkdownImageTile(source: source, host: mediaHost, label: zoomLabel, onLoaded: remember) {
                page = nil
                withImageZoom { zoomed = true }
            }
                .id(source)
                .imageZoomSource(url, in: message, cornerRadius: DataMetrics.cardRadius)
                .accessibilityHint("Touch and hold for media actions")
                .contextMenu { if let u = actionURL { mediaActions(u) } }
            #else
            MarkdownImageTile(source: source, host: mediaHost, label: zoomLabel, onLoaded: remember, onTap: open)
                .id(source)
                .quickLookZoomSource(place(url))
                .help("Open image")
                .contextMenu {
                    Button("Add to chat") { addToChat(source) }
                    Button("Draw on image") { zoomed = true }
                    if let u = actionURL { mediaActions(u) }
                }
            #endif
        } else {
            placeholder { Text("Image unavailable").textFont(12).foregroundStyle(.secondary) }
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
