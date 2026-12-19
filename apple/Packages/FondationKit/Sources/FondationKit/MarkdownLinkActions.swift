import Foundation

/// Actions T3 d'un lien de fichier ou d'un média dans une réponse (menu contextuel `MarkdownFileLink`
/// et `MediaActions`). FondationKit publie la commande ; l'app (qui connaît le projet, les panneaux
/// et les fenêtres) l'exécute.
public enum FileLinkCommand: String, Sendable, CaseIterable {
    case previewMedia, open, openDiff, openInBrowser, reveal, download
    case copyRelativePath, copyFullPath, copyURL, openInFileViewer, saveMedia, copyImage, addToChat
}

public extension Notification.Name {
    /// Objet : `[String: String]` avec "command" (`FileLinkCommand.rawValue`) et "path" (chemin ou URL).
    static let fondationFileLinkCommand = Notification.Name("fondation.fileLink.command")
}

public enum FileLinkCommands {
    @MainActor public static func post(_ command: FileLinkCommand, path: String) {
        NotificationCenter.default.post(name: .fondationFileLinkCommand, object: ["command": command.rawValue, "path": path])
    }

    static let mediaExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff", "svg", "mp4", "mov", "m4v", "webm"]
    static let browserExtensions: Set<String> = ["html", "htm", "svg", "pdf"]

    static func ext(_ path: String) -> String {
        let clean = path.split(separator: "#").first.map(String.init) ?? path
        return (clean as NSString).pathExtension.lowercased()
    }

    public static func isMedia(_ path: String) -> Bool { mediaExtensions.contains(ext(path)) }
    public static func canOpenInBrowser(_ path: String) -> Bool { browserExtensions.contains(ext(path)) }

    /// Entrées du menu d'un lien de fichier, dans l'ordre du bundle T3 : Preview media (média),
    /// Open, Open diff, Open in integrated browser (HTML, SVG, PDF), Reveal in Finder, Download,
    /// puis Copy relative path et Copy full path.
    public static func fileMenu(for path: String) -> [(title: String, command: FileLinkCommand)] {
        var items: [(String, FileLinkCommand)] = []
        if isMedia(path) { items.append(("Preview media", .previewMedia)) }
        items.append(("Open", .open))
        items.append(("Open diff", .openDiff))
        if canOpenInBrowser(path) { items.append(("Open in integrated browser", .openInBrowser)) }
        items.append(("Reveal in Finder", .reveal))
        items.append(("Download", .download))
        items.append(("Copy relative path", .copyRelativePath))
        items.append(("Copy full path", .copyFullPath))
        return items
    }

    /// Menu média T3 (`MediaActions`) : chemins pour un fichier local, URL pour une adresse web.
    public static func mediaMenu(for url: URL, isVideo: Bool = false) -> [(title: String, command: FileLinkCommand)] {
        var items: [(String, FileLinkCommand)] = []
        if url.isFileURL {
            items.append(("Copy full path", .copyFullPath))
            items.append(("Copy relative path", .copyRelativePath))
        } else {
            items.append(("Copy URL", .copyURL))
        }
        if url.isFileURL { items.append(("Open in file viewer", .openInFileViewer)) }
        items.append((isVideo ? "Save video" : "Save image", .saveMedia))
        if !isVideo { items.append(("Copy image", .copyImage)) }
        return items
    }
}

public extension Notification.Name {
    /// Objet : String. "Run in terminal" d'un bloc de code : tapé dans le terminal intégré actif.
    static let fondationTerminalRun = Notification.Name("fondation.terminal.run")
}

/// Commande "Run in terminal" en attente d'un terminal intégré pas encore ouvert.
@MainActor public enum TerminalRunQueue {
    public static var pending: String?

    /// Ouvre le terminal intégré (commande "terminal.open" de l'app) et y tape la commande.
    public static func run(_ command: String) {
        pending = command
        NotificationCenter.default.post(name: Notification.Name("fondation.command"), object: "terminal.open")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard pending == command else { return }
            NotificationCenter.default.post(name: .fondationTerminalRun, object: command)
        }
    }
}
