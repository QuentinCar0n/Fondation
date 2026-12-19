import Foundation
import SwiftUI
import UniformTypeIdentifiers

// Logique partagée Mac / iOS des pièces jointes du composer : type d'un fichier (icône, teinte, libellé),
// limites T3 et messages d'erreur doux. Valeurs de T3 (bundle desktop) :
// PROVIDER_SEND_TURN_MAX_FILE_BYTES = 50 MB, PROVIDER_SEND_TURN_MAX_IMAGE_BYTES = 10 MB,
// PROVIDER_SEND_TURN_MAX_TOTAL_IMAGE_BYTES = 80 MB, 100 pièces au plus par message.
// Textes T3 : "'<name>' exceeds the <size> attachment limit." et "The attachment limit has been reached.".

public enum AttachmentKind: String, Sendable, CaseIterable {
    case image, video, audio, pdf, code, text, archive, spreadsheet, presentation, document, other

    private static let codeExt: Set<String> = [
        "swift", "rs", "go", "py", "js", "jsx", "ts", "tsx", "mjs", "cjs", "c", "h", "cc", "cpp", "hpp", "m", "mm",
        "java", "kt", "kts", "rb", "php", "cs", "sh", "zsh", "bash", "fish", "sql", "html", "css", "scss", "vue",
        "svelte", "json", "yaml", "yml", "toml", "xml", "plist", "gradle", "lua", "dart", "zig", "ex", "exs", "hs",
        "scala", "r", "pl", "ini", "env", "dockerfile", "makefile", "proto", "graphql", "ipynb"
    ]
    private static let textExt: Set<String> = ["txt", "md", "markdown", "rtf", "log", "rst", "tex", "srt", "vtt"]
    private static let archiveExt: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst"]
    private static let sheetExt: Set<String> = ["csv", "tsv", "xls", "xlsx", "numbers", "ods"]
    private static let slidesExt: Set<String> = ["ppt", "pptx", "key", "odp"]
    private static let docExt: Set<String> = ["doc", "docx", "pages", "odt", "epub"]

    public static func of(filename: String, mime: String = "") -> AttachmentKind {
        let ext = (filename as NSString).pathExtension.lowercased()
        let base = (filename as NSString).lastPathComponent.lowercased()
        if mime.hasPrefix("image/") || ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tiff", "bmp", "svg"].contains(ext) {
            return ext == "svg" ? .code : .image
        }
        if mime.hasPrefix("video/") || ["mov", "mp4", "m4v", "avi", "mkv", "webm"].contains(ext) { return .video }
        if mime.hasPrefix("audio/") || ["mp3", "m4a", "wav", "aac", "flac", "ogg", "aiff"].contains(ext) { return .audio }
        if mime == "application/pdf" || ext == "pdf" { return .pdf }
        if archiveExt.contains(ext) || mime.contains("zip") { return .archive }
        if sheetExt.contains(ext) { return .spreadsheet }
        if slidesExt.contains(ext) { return .presentation }
        if docExt.contains(ext) { return .document }
        if codeExt.contains(ext) || base == "dockerfile" || base == "makefile" { return .code }
        if textExt.contains(ext) || mime.hasPrefix("text/") { return .text }
        return .other
    }

    public static func of(_ asset: AssetRef) -> AttachmentKind { of(filename: asset.filename, mime: asset.mime) }

    /// SF Symbol du type.
    public var symbol: String {
        switch self {
        case .image: "photo"
        case .video: "play.rectangle.fill"
        case .audio: "waveform"
        case .pdf: "doc.richtext.fill"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .text: "doc.text.fill"
        case .archive: "doc.zipper"
        case .spreadsheet: "tablecells.fill"
        case .presentation: "rectangle.on.rectangle.angled.fill"
        case .document: "doc.fill"
        case .other: "doc.fill"
        }
    }

    /// Teinte de la pastille d'icône (rouge PDF, bleu code, etc.).
    public var tint: Color {
        switch self {
        case .image: Color(red: 0.36, green: 0.62, blue: 0.98)
        case .video: Color(red: 0.69, green: 0.45, blue: 0.98)
        case .audio: Color(red: 0.98, green: 0.45, blue: 0.62)
        case .pdf: Color(red: 0.95, green: 0.33, blue: 0.29)
        case .code: Color(red: 0.32, green: 0.62, blue: 0.98)
        case .text: Color(red: 0.62, green: 0.64, blue: 0.68)
        case .archive: Color(red: 0.96, green: 0.68, blue: 0.23)
        case .spreadsheet: Color(red: 0.25, green: 0.75, blue: 0.45)
        case .presentation: Color(red: 0.98, green: 0.55, blue: 0.24)
        case .document: Color(red: 0.30, green: 0.52, blue: 0.95)
        case .other: Color(red: 0.55, green: 0.57, blue: 0.62)
        }
    }

    /// Libellé court sous le nom : extension en majuscules (PDF, ZIP, SWIFT), sinon "File".
    public static func badge(filename: String, mime: String = "") -> String {
        let ext = (filename as NSString).pathExtension
        if mime == "application/pdf" { return "PDF" }
        return ext.isEmpty || ext.count > 8 ? "File" : ext.uppercased()
    }
}

public enum AttachmentLimits {
    public static let maxCount = 100
    public static let maxFileBytes = 50 * 1024 * 1024
    public static let maxImageBytes = 10 * 1024 * 1024
    public static let maxTotalImageBytes = 80 * 1024 * 1024
    /// Côté le plus long d'une image redimensionnée (réglage "Resize image attachments").
    public static let resizeLongestEdge: CGFloat = 2000

    public struct Candidate: Sendable, Equatable {
        public let filename: String
        public let mime: String
        public let bytes: Int
        public init(filename: String, mime: String, bytes: Int) {
            self.filename = filename
            self.mime = mime
            self.bytes = bytes
        }
        var isImage: Bool { mime.hasPrefix("image/") }
        /// Image the providers cannot read (T3 accepts GIF, HEIC, HEIF, JPEG, PNG, WebP). SVG stays a text file.
        var isUnsupportedImage: Bool {
            isImage && mime != "image/svg+xml" && !AttachmentLimits.imageMimes.contains(mime)
        }
    }

    /// Image types sent to providers as images.
    public static let imageMimes: Set<String> = ["image/gif", "image/heic", "image/heif", "image/jpeg", "image/jpg", "image/png", "image/webp"]

    public enum Rejection: Sendable, Equatable {
        case tooMany
        case tooLarge(name: String, limit: Int)
        case totalImagesTooLarge
        case unsupportedImage(name: String)
    }

    public struct Verdict: Sendable, Equatable {
        public var accepted: [Int] = []
        public var rejections: [Rejection] = []
    }

    /// Trie les fichiers entrants : `existingCount` pièces déjà dans le brouillon (envoyées ou en cours),
    /// `existingImageBytes` octets d'images déjà présents. Garde l'ordre, refuse ce qui dépasse.
    public static func check(_ incoming: [Candidate], existingCount: Int, existingImageBytes: Int = 0) -> Verdict {
        var v = Verdict()
        var count = existingCount
        var imageBytes = existingImageBytes
        var saidTooMany = false
        for (i, c) in incoming.enumerated() {
            if c.isUnsupportedImage { v.rejections.append(.unsupportedImage(name: c.filename)); continue }
            let limit = c.isImage ? maxImageBytes : maxFileBytes
            if c.bytes > limit { v.rejections.append(.tooLarge(name: c.filename, limit: limit)); continue }
            if count >= maxCount {
                if !saidTooMany { v.rejections.append(.tooMany); saidTooMany = true }
                continue
            }
            if c.isImage && imageBytes + c.bytes > maxTotalImageBytes {
                if !v.rejections.contains(.totalImagesTooLarge) { v.rejections.append(.totalImagesTooLarge) }
                continue
            }
            v.accepted.append(i)
            count += 1
            if c.isImage { imageBytes += c.bytes }
        }
        return v
    }

    public static func sizeLabel(_ bytes: Int) -> String {
        "\(bytes / (1024 * 1024)) MB"
    }

    /// Texte T3 de chaque refus, une ligne par refus.
    public static func message(_ r: Rejection) -> String {
        switch r {
        case .tooMany: "The attachment limit has been reached."
        case let .tooLarge(name, limit): "'\(name)' exceeds the \(sizeLabel(limit)) attachment limit."
        case .totalImagesTooLarge: "Images in this message exceed the \(sizeLabel(maxTotalImageBytes)) total limit."
        case let .unsupportedImage(name): "'\(name)' is not a supported image type. Attach GIF, HEIC, HEIF, JPEG, PNG, or WebP images."
        }
    }

    public static func message(_ rs: [Rejection]) -> String? {
        rs.isEmpty ? nil : rs.map(message).joined(separator: "\n")
    }

    /// MIME d'un nom de fichier (repli application/octet-stream).
    public static func mime(for filename: String) -> String {
        UTType(filenameExtension: (filename as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    public static func byteLabel(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
