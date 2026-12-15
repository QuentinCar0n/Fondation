import SwiftUI
import QuickLook
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

// Pièces jointes d'un message utilisateur dans la timeline (T3 ThreadRouteView) :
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
    @State private var previewURL: URL?
    @State private var downloaded: Set<String> = []
    /// T3 iOS ThreadFeed shareFile : alerte "Could not open attachment" quand le fichier n'arrive pas.
    @State private var openFailed = false

    private func isImage(_ a: AssetRef) -> Bool { a.mime.hasPrefix("image/") }

    /// T3 iOS ThreadFeed : "Open <name>" (images et fichiers) ; le Mac garde "Preview <name>" (web).
    #if os(iOS)
    static let openVerb = "Open"
    #else
    static let openVerb = "Preview"
    #endif

    /// T3 iOS : valeur "<TYPE>, <taille>" (PDF, extension en majuscules, sinon File).
    static func fileValue(_ a: AssetRef) -> String {
        let ext = (a.filename as NSString).pathExtension
        let type = a.mime == "application/pdf" ? "PDF" : (ext.isEmpty || ext.count > 8 ? "File" : ext.uppercased())
        return "\(type), \(ByteCountFormatter.string(fromByteCount: Int64(a.sizeBytes), countStyle: .file))"
    }

    /// Mac (T3 web ChatMarkdown) : "Image attachment, <name>, <size>" ; iPhone (T3 mobile) : "Open <name>".
    static func imageLabel(_ a: AssetRef) -> String {
        #if os(macOS)
        "Image attachment, \(a.filename), \(ByteCountFormatter.string(fromByteCount: Int64(a.sizeBytes), countStyle: .file))"
        #else
        "\(openVerb) \(a.filename)"
        #endif
    }

    /// Mac (T3 web ReadOnlyThreadTimeline) : "File attachment, <name>, <size>" ; iPhone : verbe + nom, type et taille en valeur.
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
                        Button { Task { await preview(a) } } label: {
                            TimelineAttachmentThumb(attachment: a)
                        }
                        .buttonStyle(.plain)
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
        .quickLookPreview($previewURL)
        #if os(iOS)
        .alert("Could not open attachment", isPresented: $openFailed) {
            Button("OK", role: .cancel) {}
        } message: { Text("The attachment is unavailable.") }
        #endif
    }

    private func preview(_ a: AssetRef) async {
        guard let loader else { return }
        let url = await loader(a)
        previewURL = url
        if url == nil { openFailed = true }
    }

    /// T3 "Download" : copie dans le dossier Téléchargements (sur iOS, celui de l'app).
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

private struct TimelineAttachmentThumb: View {
    @Environment(\.timelineAssetLoader) private var loader
    let attachment: AssetRef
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
