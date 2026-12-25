import Foundation
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

// The attachments of the messages that are already on this device (#25). The hash of a file names its
// bytes: what was sent from here, or opened once, is not asked from the host again.

enum AttachmentFiles {
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fondation-preview", isDirectory: true)

    /// Each file keeps its own name: a preview and a share show it.
    static func place(_ asset: AssetRef, in dir: URL = folder) -> URL {
        // Both come from the host, and make a path here.
        let hash = asset.hashBlake3.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let name = asset.filename.replacingOccurrences(of: "/", with: "_")
        return dir.appendingPathComponent(hash, isDirectory: true)
            .appendingPathComponent(["", ".", ".."].contains(name) ? "attachment" : name)
    }

    /// The file of `asset` when it is here with all its bytes, also when they came under another name.
    static func ready(_ asset: AssetRef, in dir: URL = folder) -> URL? {
        let file = place(asset, in: dir), fm = FileManager.default
        if isWhole(file, asset) { return file }
        let same = try? fm.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil,
                                               options: .skipsHiddenFiles)
        guard let other = same?.first(where: { isWhole($0, asset) }) else { return nil }
        return (try? fm.copyItem(at: other, to: file)) == nil ? other : file
    }

    private static func isWhole(_ file: URL, _ asset: AssetRef) -> Bool {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return size > 0 && UInt64(size) == asset.sizeBytes
    }

    /// The file on this device, else the one `loader` brings from the host.
    @MainActor static func file(_ asset: AssetRef, in dir: URL = folder,
                                loader: (@MainActor (AssetRef) async -> URL?)?) async -> URL? {
        if let here = ready(asset, in: dir) { return here }
        return await loader?(asset)
    }

    /// Writes the bytes of `asset`, away from the main thread.
    static func keep(_ data: Data, as asset: AssetRef, in dir: URL = folder) async -> URL? {
        let file = place(asset, in: dir)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            return file
        } catch {
            return nil
        }
    }

    /// What this device just sent stays here, with the thumbnail that its message shows in its first frame.
    static func sent(_ asset: AssetRef?, _ data: Data, in dir: URL = folder) async -> AssetRef? {
        if let asset, let file = await keep(data, as: asset, in: dir), asset.mime.hasPrefix("image/") {
            _ = await AttachmentThumbs.load(asset, from: file)
        }
        return asset
    }
}

extension FondationStoreViewModel {
    /// Uploads a file the person picked on this device.
    func uploadFile(_ url: URL) async -> AssetRef? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return await uploadAttachment(filename: url.lastPathComponent, mime: mime, data: data)
    }
}

/// The small images of the sent messages, by hash. A row that comes back on screen, or the row of the host
/// that replaces the local one, reads them in its first frame.
enum AttachmentThumbs {
    private static let cache: UncheckedBox<NSCache<NSString, MarkdownDecodedImage>> = {
        let cache = NSCache<NSString, MarkdownDecodedImage>()
        cache.totalCostLimit = 24 << 20
        return UncheckedBox(cache)
    }()

    static func cached(_ asset: AssetRef) -> MarkdownDecodedImage? {
        cache.value.object(forKey: asset.hashBlake3 as NSString)
    }

    static func load(_ asset: AssetRef, from file: URL) async -> MarkdownDecodedImage? {
        if let here = cached(asset) { return here }
        guard let image = await decoded(file) else { return nil }
        cache.value.setObject(image, forKey: asset.hashBlake3 as NSString, cost: image.cgImage.bytesPerRow * image.cgImage.height)
        return image
    }

    private static func decoded(_ file: URL) async -> MarkdownDecodedImage? {
        // The short side fills the 64 pt of the thumbnail on a 3x screen, whatever the shape of the image.
        let meta = MarkdownImageLoader.localMeta(file)
        let width = MarkdownImageLoader.bucket(Int(192 * max(1, meta?.aspectRatio ?? 1)))
        let image = try? await MarkdownImageLoader.shared.image(.local(file), host: nil, width: width, meta: meta)
        #if os(macOS)
        if image == nil, !Task.isCancelled { return drawn(file) }
        #endif
        return image
    }

    #if os(macOS)
    /// An SVG: ImageIO does not read it, AppKit does.
    private static func drawn(_ file: URL) -> MarkdownDecodedImage? {
        guard let image = NSImage(contentsOf: file), image.size.width > 0, image.size.height > 0 else { return nil }
        let short = min(image.size.width, image.size.height), long = max(image.size.width, image.size.height)
        let scale = min(192 / short, 2_048 / long)
        image.size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil).map { MarkdownDecodedImage(cgImage: $0, data: nil) }
    }
    #endif
}
