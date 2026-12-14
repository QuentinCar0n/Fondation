import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Image Markdown d'un message (T3 mobile `ThreadMarkdownImage`) :
/// - cadre 16:9 arrondi (10) tant que la taille est inconnue, "Loading image…" pendant le chargement ;
/// - "Image unavailable" si l'adresse est invalide ou si le chargement échoue ;
/// - libellé d'accessibilité = texte alternatif, sinon "Markdown image", indice "Touch and hold for media actions" ;
/// - appui : plein écran ; appui long : actions média T3 (Copy URL, Save image, Share) ; légende = texte alternatif.
public struct MarkdownImageBlock: View {
    let alt: String
    let url: String
    @Environment(\.markdownMediaGallery) private var gallery
    @State private var zoomed = false
    @State private var loaded: Image?
    #if canImport(UIKit)
    @State private var uiImage: UIImage?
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

    private var label: String { alt.isEmpty ? "Markdown image" : alt }

    /// [threads-B2] Audio et documents : pas de légende sous la carte (T3 la remplace par la carte ou le lien).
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
        .fullScreenCover(isPresented: $zoomed) { zoomView }
        #else
        // T3 ExpandedImageDialog : Previous / Next media dans les images du message, Draw on image, Add to chat.
        .sheet(isPresented: $zoomed) {
            ExpandedMediaView(urls: gallery.isEmpty ? [url] : gallery, index: gallery.firstIndex(of: url) ?? 0, alt: alt) { zoomed = false }
                .frame(minWidth: 720, minHeight: 520)
        }
        #endif
    }

    @ViewBuilder private var content: some View {
        #if os(iOS)
        if let u = resolvedURL, MarkdownMediaURL.isVideo(u) {
            MarkdownVideoPreview(url: u, label: alt.isEmpty ? "Markdown video" : alt) { mediaActions(u) }
        } else if let u = resolvedURL, MarkdownB2MediaKind.of(u) == .audio {
            MarkdownAudioPreview(url: u, alt: alt) // [threads-B2] T3 ThreadInlineFilePreview
        } else if let u = resolvedURL ?? URL(string: url), MarkdownB2MediaKind.of(u) == .file {
            MarkdownFileMediaLink(url: u, alt: alt) // [threads-B2] T3 « Open <name> »
        } else { imageContent }
        #else
        imageContent
        #endif
    }

    @ViewBuilder private var imageContent: some View {
        if let u = resolvedURL {
            AsyncImage(url: u, transaction: Transaction(animation: .easeOut(duration: 0.15))) { phase in
                switch phase {
                case .success(let img):
                    Button { zoomed = true } label: {
                        img.resizable().scaledToFit()
                            .frame(maxWidth: Self.maxWidth, alignment: .leading)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .contentShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                        .onAppear { remember(img, url: u) }
                        .accessibilityAddTraits(.isImage)
                        .accessibilityLabel(label)
                        .accessibilityHint("Touch and hold for media actions")
                        .contextMenu { mediaActions(u) }
                case .failure:
                    placeholder { Text("Image unavailable").font(.system(size: 12)).foregroundStyle(.secondary) }
                default:
                    placeholder { Text("Loading image…").font(.system(size: 12)).foregroundStyle(.secondary) }
                }
            }
        } else {
            placeholder { Text("Image unavailable").font(.system(size: 12)).foregroundStyle(.secondary) }
        }
    }

    private func placeholder<V: View>(@ViewBuilder _ inner: () -> V) -> some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(Color.secondary.opacity(0.12))
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxWidth: Self.maxWidth)
            .overlay(inner().multilineTextAlignment(.center).padding(.horizontal, 12))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits([.isButton, .isImage])
            .accessibilityLabel(label)
    }

    private func remember(_ img: Image, url: URL) {
        loaded = img
        #if canImport(UIKit)
        if uiImage == nil {
            Task.detached(priority: .utility) {
                guard let data = try? Data(contentsOf: url), let ui = UIImage(data: data) else { return }
                await MainActor.run { uiImage = ui }
            }
        }
        #endif
    }

    @ViewBuilder private func mediaActions(_ u: URL) -> some View {
        #if os(macOS)
        // Menu média T3 (MediaActions) : Copy full path, Copy relative path / Copy URL, Open in file viewer,
        // Save image, Copy image.
        ForEach(FileLinkCommands.mediaMenu(for: u, isVideo: MarkdownMediaURL.isVideo(u)), id: \.title) { item in
            Button(item.title) { FileLinkCommands.post(item.command, path: u.isFileURL ? u.path : u.absoluteString) }
        }
        #endif
        #if os(iOS)
        // T3 iOS useMediaActions (state/mediaActions.ts) : Copy full path / Copy relative path / Open in file
        // viewer pour un fichier, Copy URL pour une adresse, puis Save image (photothèque) et Share.
        let path = u.isFileURL ? u.path : u.absoluteString
        // mediaActions.ts:218 : « Add to chat » en tête, joint l'image au composer du fil.
        Button("Add to chat") {
            if u.isFileURL { FileLinkCommands.post(.addToChat, path: u.path) }
            else if let data = uiImage?.pngData() {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("image-\(UUID().uuidString.prefix(8)).png")
                if (try? data.write(to: file)) != nil { FileLinkCommands.post(.addToChat, path: file.path) }
            }
        }
        .disabled(MediaBusy.shared.job(u) != nil || (uiImage == nil && !u.isFileURL))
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
        Button(job == .share ? "Opening share sheet…" : "Share") { MediaBusy.shared.share(u) }
            .disabled(job != nil)
        #elseif canImport(UIKit)
        Button { if let ui = uiImage { UIPasteboard.general.image = ui } } label: {
            Label("Copy image", systemImage: "doc.on.doc")
        }
        .disabled(uiImage == nil)
        #endif
    }

    private var zoomView: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let loaded { loaded.resizable().scaledToFit() }
            }
            .navigationTitle(alt.isEmpty ? "Image" : alt)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { zoomed = false } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
                #if os(iOS)
                // [ios-screens] T3 ExpandedImageDialog : les actions du média restent joignables en plein écran
                // (même menu que l'appui long, dont « Add to chat »).
                ToolbarItem(placement: .primaryAction) {
                    if let u = resolvedURL {
                        Menu { mediaActions(u) } label: { Image(systemName: "ellipsis") }
                            .accessibilityLabel("Media actions")
                    }
                }
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: .fondationFileLinkCommand)) { _ in zoomed = false }
        }
    }
}
