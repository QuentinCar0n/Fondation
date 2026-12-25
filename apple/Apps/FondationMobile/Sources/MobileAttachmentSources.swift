import FondationKit
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// A file the person chose, before its bytes: what its place in the strip needs at once, and how to read it. A
/// photo can come from iCloud, ten of them take a while (#25).
struct MobileIncomingSource {
    let filename: String
    let mime: String
    /// Nil: not read. The reason is in `MobileAttachmentIntake.readWarnings` when there is one.
    let read: @MainActor () async -> MobileIncomingFile?
}

/// One source per file, in the order they were chosen, for `MobileScreensUploadQueue.attach`.
extension MobileAttachmentIntake {
    static func sources(files: [MobileIncomingFile]) -> [MobileIncomingSource] {
        files.map { file in MobileIncomingSource(filename: file.filename, mime: file.mime) { file } }
    }

    static func sources(photos: [PhotosPickerItem]) -> [MobileIncomingSource] {
        photos.enumerated().map { i, item -> MobileIncomingSource in
            let types = item.supportedContentTypes
            let type = types.first(where: { $0.conforms(to: .image) || $0.conforms(to: .movie) }) ?? types.first
            let name = "Photo\(i + 1)"
            let filename = "\(name).\(type?.preferredFilenameExtension ?? "jpg")", mime = type?.preferredMIMEType ?? "image/jpeg"
            return MobileIncomingSource(filename: filename, mime: mime) {
                guard let data = try? await item.loadTransferable(type: Data.self) else {
                    readWarnings.append(.failedToRead(name: name))
                    return nil
                }
                if let type, !type.conforms(to: .image), !type.conforms(to: .movie) {
                    readWarnings.append(.unsupportedFileType(name: name))
                    return nil
                }
                return MobileIncomingFile(filename: filename, mime: mime, data: data)
            }
        }
    }

    /// Photos of the tray's strip. Their real names come with their bytes.
    static func sources(assets: [PHAsset]) -> [MobileIncomingSource] {
        assets.enumerated().map { i, asset -> MobileIncomingSource in
            let video = asset.mediaType == .video
            return MobileIncomingSource(filename: "Photo\(i + 1)", mime: video ? "video/quicktime" : "image/jpeg") {
                await load(assets: [asset], first: i).first
            }
        }
    }

    static func sources(urls: [URL]) -> [MobileIncomingSource] {
        urls.map { url -> MobileIncomingSource in
            let name = url.lastPathComponent
            return MobileIncomingSource(filename: name, mime: AttachmentLimits.mime(for: name)) { await load(urls: [url]).first }
        }
    }

    /// Glisser-déposer et presse-papiers. Un simple texte (sans nom de fichier) est laissé au champ de saisie.
    static func sources(providers: [NSItemProvider]) -> [MobileIncomingSource] {
        providers.enumerated().compactMap { i, provider -> MobileIncomingSource? in
            let types = provider.registeredContentTypes
            let textOnly = types.allSatisfy { $0.conforms(to: .text) || $0.conforms(to: .url) }
            if textOnly, provider.suggestedName == nil, !types.contains(where: { $0.conforms(to: .fileURL) }) { return nil }
            let type = types.first(where: { $0.conforms(to: .image) }) ?? types.first(where: { !$0.conforms(to: .url) }) ?? types.first
            let name = provider.suggestedName ?? (type?.conforms(to: .image) == true ? "Image\(i + 1)" : "File\(i + 1)")
            return MobileIncomingSource(filename: name, mime: type?.preferredMIMEType ?? AttachmentLimits.mime(for: name)) {
                await load(provider: provider, index: i)
            }
        }
    }

    static func pasteboardSources() -> [MobileIncomingSource] { sources(providers: UIPasteboard.general.itemProviders) }
}
