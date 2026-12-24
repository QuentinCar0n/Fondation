import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Save, share and copy a media (#29). The whole file comes first, with its progress on the card, then
/// the screens of the system take it from the disk: a video can be 1 GB, so it never sits in memory.
@MainActor @Observable
final class MediaExport {
    static let shared = MediaExport()

    enum Job { case save, share, copy }

    /// How much of it is here, 0 to 1, by set of files.
    private var running: [String: Double] = [:]
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]

    /// Nil when nobody waits.
    func progress(_ files: [MediaFile]) -> Double? { running[Self.key(files)] }

    func start(_ job: Job, _ files: [MediaFile], from anchor: MediaAnchor) {
        let key = Self.key(files)
        guard tasks[key] == nil else { return }
        running[key] = 0
        tasks[key] = Task {
            do {
                let urls = try await Self.fetch(files) { self.advance(key, $0) }
                guard !Task.isCancelled else { return }
                end(key)
                try await Self.finish(job, files, urls, anchor)
            } catch {
                guard !Task.isCancelled else { return }
                end(key)
                Self.tell(job, files, error)
            }
        }
    }

    func cancel(_ files: [MediaFile]) {
        let key = Self.key(files)
        tasks[key]?.cancel()
        end(key)
    }

    private func end(_ key: String) { (running[key], tasks[key]) = (nil, nil) }

    private func advance(_ key: String, _ part: Double) {
        if let now = running[key], part > now { running[key] = part }
    }

    private static func key(_ files: [MediaFile]) -> String { files.map(\.id).joined(separator: "+") }

    // MARK: The files

    static func fetch(_ files: [MediaFile], cache: MediaFileCache = .shared, progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> [URL] {
        var urls: [URL] = []
        for (i, file) in files.enumerated() {
            let before = Double(i), all = Double(files.count)
            switch file.place {
            case .daemon(let ref):
                urls.append(try await cache.file(ref) { part in
                    Task { @MainActor in progress((before + part) / all) }
                })
            case .url(let url) where url.isFileURL: urls.append(url)
            case .url(let url): urls.append(try await download(url, file.filename))
            case .host: throw MediaFileError.elsewhere
            }
            try Task.checkCancellation()
        }
        return urls
    }

    private static func download(_ url: URL, _ name: String) async throws -> URL {
        let (temporary, response) = try await DaemonClient.shared.download(from: url)
        guard (200..<300).contains(DaemonClient.status(response)) else { throw MediaFileError.refused("The host refused this file.") }
        return try inFolder(of: name) { try FileManager.default.moveItem(at: temporary, to: $0) }
    }

    /// A copy a person can change, under the name of the file: it shares its bytes with the original
    /// until then, and the one in the cache stays as it was sent.
    static func copy(_ url: URL) throws -> URL { try inFolder(of: url.lastPathComponent) { try FileManager.default.copyItem(at: url, to: $0) } }

    /// A file of its own for a picture cited in a message, wherever its bytes are.
    static func file(_ source: MarkdownMediaSource, host: MarkdownMediaHost?) async throws -> URL {
        if case .local(let url) = source { return try copy(url) }
        let meta = try await MarkdownImageLoader.shared.meta(source, host: host)
        guard let data = try await MarkdownImageLoader.shared.image(source, host: host, width: nil, meta: meta).data else { throw MarkdownMediaError.undecodable }
        return try inFolder(of: name(source.fileName, for: data)) { try data.write(to: $0) }
    }

    /// A web address often has no extension, and the system reads the type of a file from it.
    static func name(_ name: String, for data: Data) -> String {
        if UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .image) == true { return name }
        let type = CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
        return "\(name).\(type?.preferredFilenameExtension ?? "png")"
    }

    private static func inFolder(of name: String, _ write: (URL) throws -> Void) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "media-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = name.replacingOccurrences(of: "/", with: "-")
        let url = folder.appending(path: name.isEmpty || name == "-" ? "file" : name)
        try write(url)
        return url
    }

    /// Names of files saved together in one folder: two files never take the same one.
    static func names(_ files: [URL], in folder: URL, exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> [URL] {
        var taken: Set<String> = []
        return files.map { file in
            let stem = file.deletingPathExtension().lastPathComponent, ext = file.pathExtension
            var to = folder.appending(path: file.lastPathComponent), n = 2
            while taken.contains(to.path) || exists(to) {
                to = folder.appending(path: ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
                n += 1
            }
            taken.insert(to.path)
            return to
        }
    }

    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    // MARK: Words

    static func noun(_ files: [MediaFile]) -> String {
        let kind = switch files.first?.kind {
        case .video: "video"
        case .audio: "audio"
        default: "image"
        }
        return files.count > 1 ? "\(files.count) \(kind)s" : kind
    }

    static func failureTitle(_ job: Job, _ files: [MediaFile]) -> String {
        switch job {
        case .save: "Could not save \(noun(files))"
        case .share: "Could not share \(noun(files))"
        case .copy: "Could not copy \(noun(files))"
        }
    }

    private static func tell(_ job: Job, _ files: [MediaFile], _ error: any Error) { say(failureTitle(job, files), error) }

    private static func reason(_ error: any Error) -> String {
        if let why = (error as? MediaFileError)?.message ?? (error as? MarkdownMediaError)?.message { return why }
        return error is URLError ? MediaFileError.offline.message : error.localizedDescription
    }
}

#if os(iOS)
import UIKit

extension MediaExport {
    private static func finish(_ job: Job, _ files: [MediaFile], _ urls: [URL], _ anchor: MediaAnchor) async throws {
        switch job {
        case .save:
            if files.first?.kind == .audio {
                // Photos takes no sound.
                show(UIDocumentPickerViewController(forExporting: urls, asCopy: true), from: anchor)
            } else {
                await MediaLibrarySaver.perform(files: zip(files, urls).map { (url: $1, isVideo: $0.kind == .video, filename: $1.lastPathComponent) },
                                                failure: failureTitle(.save, files))
            }
        case .share: show(UIActivityViewController(activityItems: urls, applicationActivities: nil), from: anchor)
        case .copy:
            UIPasteboard.general.setItemProviders(urls.compactMap { NSItemProvider(contentsOf: $0) }, localOnly: false, expirationDate: nil)
            Haptics.success()
        }
    }

    static func say(_ title: String, _ error: any Error) { MediaLibrarySaver.alert(title: title, message: reason(error)) }

    private static func show(_ screen: UIViewController, from anchor: MediaAnchor) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard var top = (anchor.view?.window ?? scenes.first { $0.activationState == .foregroundActive }?.keyWindow)?.rootViewController else { return }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        // On iPad the sheet points at the button, or at the top of the screen when it is gone.
        if let pop = screen.popoverPresentationController {
            let button = anchor.view.flatMap { $0.window == nil ? nil : $0 }
            pop.sourceView = button ?? top.view
            pop.sourceRect = button?.bounds ?? CGRect(x: top.view.bounds.maxX - 44, y: top.view.safeAreaInsets.top, width: 1, height: 44)
        }
        top.present(screen, animated: true)
    }
}
#else
import AppKit

extension MediaExport {
    private static func finish(_ job: Job, _ files: [MediaFile], _ urls: [URL], _ anchor: MediaAnchor) async throws {
        switch job {
        case .save:
            guard let places = await places(for: urls) else { return }
            try write(urls, to: places)
        case .share:
            guard let view = anchor.view ?? NSApp.keyWindow?.contentView else { return }
            NSSharingServicePicker(items: urls).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        case .copy:
            let board = NSPasteboard.general
            board.clearContents()
            board.writeObjects(urls.compactMap { NSImage(contentsOf: $0) })
        }
    }

    static func write(_ urls: [URL], to places: [URL]) throws {
        for (from, to) in zip(urls, places) {
            // The panel asked before it gave the place of another file: that one goes once the new one is written.
            if FileManager.default.fileExists(atPath: to.path) {
                _ = try FileManager.default.replaceItemAt(to, withItemAt: copy(from))
            } else {
                try FileManager.default.copyItem(at: from, to: to)
            }
        }
    }

    /// Where the person wants them. Nil when they changed their mind.
    private static func places(for urls: [URL]) async -> [URL]? {
        if urls.count == 1 {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = urls[0].lastPathComponent
            panel.canCreateDirectories = true
            guard await panel.begin() == .OK, let to = panel.url else { return nil }
            return [to]
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save"
        guard await panel.begin() == .OK, let folder = panel.url else { return nil }
        return names(urls, in: folder)
    }

    static func say(_ title: String, _ error: any Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = reason(error)
        if let window = NSApp.keyWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }
}
#endif

/// The ⋯ button of a card on screen: the share sheet of the iPad and of the Mac comes out of it.
@MainActor
final class MediaAnchor {
    #if os(iOS)
    weak var view: UIView?
    #else
    weak var view: NSView?
    #endif
}

#if os(iOS)
struct MediaAnchorView: UIViewRepresentable {
    let anchor: MediaAnchor
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { anchor.view = view }
}
#else
struct MediaAnchorView: NSViewRepresentable {
    let anchor: MediaAnchor
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}
#endif
