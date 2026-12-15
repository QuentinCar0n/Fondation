import Foundation

// Tri des fichiers entrants, avec les messages T3 mot pour mot :
// - partage entrant (T3 features/sharing/incoming-share-model.ts) : taille inconnue, fichier vide,
//   type d'image refusé, image de plus de 10 MB, fichiers refusés par un serveur sans pièces jointes ;
// - lecture d'une pièce du composer (T3 lib/composerImages.ts, lib/attachmentUpload.ts).

/// Avertissement d'un fichier écarté, affiché sous le composer.
public enum IntakeWarning: Sendable, Equatable {
    /// Le serveur n'accepte pas les fichiers (images seulement).
    case filesUnsupported(name: String)
    case sizeUnknown(name: String)
    case emptyOrUnreadable(name: String)
    case unreadable(name: String)
    case unsupportedImageType(name: String)
    case imageTooLarge(name: String)
    case fileTooLarge(name: String, limit: Int)
    /// Lecture d'une photo de la photothèque échouée.
    case failedToRead(name: String)
    case unsupportedFileType(name: String)
    /// Envoi d'une image dont le type n'a pas d'équivalent fournisseur.
    case unsupportedUploadImageType(name: String)

    public var message: String {
        switch self {
        case let .filesUnsupported(n): "'\(n)' was skipped because this server does not support files."
        case let .sizeUnknown(n): "The size of '\(n)' could not be determined."
        case let .emptyOrUnreadable(n): "'\(n)' is empty or could not be read."
        case let .unreadable(n): "Could not read '\(n)'."
        case let .unsupportedImageType(n): "'\(n)' is not a supported image type."
        case let .imageTooLarge(n): "'\(n)' exceeds the 10 MB attachment limit."
        case let .fileTooLarge(n, limit): "'\(n)' exceeds the \(AttachmentLimits.sizeLabel(limit)) attachment limit."
        case let .failedToRead(n): "Failed to read '\(n)'."
        case let .unsupportedFileType(n): "Unsupported file type for '\(n)'."
        case let .unsupportedUploadImageType(n): "Unsupported image type for '\(n)'."
        }
    }
}

public enum IncomingShareIntake {
    /// Types d'image acceptés par les fournisseurs (T3 PROVIDER_SEND_TURN_SUPPORTED_IMAGE_MIME_TYPES).
    public static let supportedImageMimeTypes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]

    public struct Item: Sendable, Equatable {
        public let name: String
        public let mime: String
        /// Taille mesurée, nil si elle n'a pas pu être lue.
        public let bytes: Int?
        public init(name: String, mime: String, bytes: Int?) {
            self.name = name
            self.mime = mime.lowercased()
            self.bytes = bytes
        }
        public var isImage: Bool { mime.hasPrefix("image/") }
    }

    /// Garde ce qui peut partir, un avertissement par fichier écarté, dans l'ordre (T3 buildIncomingShareDraft).
    /// HEIC et HEIF passent : l'app les convertit en JPEG avant l'envoi.
    public static func evaluate(_ items: [Item], serverSupportsFiles: Bool = true) -> (accepted: [Int], warnings: [IntakeWarning]) {
        var accepted: [Int] = []
        var warnings: [IntakeWarning] = []
        for (i, it) in items.enumerated() {
            guard let bytes = it.bytes else { warnings.append(.sizeUnknown(name: it.name)); continue }
            if bytes <= 0 { warnings.append(.emptyOrUnreadable(name: it.name)); continue }
            if it.isImage {
                let convertible = it.mime.contains("heic") || it.mime.contains("heif")
                if !supportedImageMimeTypes.contains(it.mime) && !convertible {
                    warnings.append(.unsupportedImageType(name: it.name)); continue
                }
                if bytes > AttachmentLimits.maxImageBytes && !convertible {
                    warnings.append(.imageTooLarge(name: it.name)); continue
                }
            } else {
                if !serverSupportsFiles { warnings.append(.filesUnsupported(name: it.name)); continue }
                if bytes > AttachmentLimits.maxFileBytes {
                    warnings.append(.fileTooLarge(name: it.name, limit: AttachmentLimits.maxFileBytes)); continue
                }
            }
            accepted.append(i)
        }
        return (accepted, warnings)
    }

    /// Une ligne par avertissement, nil s'il n'y en a pas.
    public static func message(_ warnings: [IntakeWarning]) -> String? {
        warnings.isEmpty ? nil : warnings.map(\.message).joined(separator: "\n")
    }
}
