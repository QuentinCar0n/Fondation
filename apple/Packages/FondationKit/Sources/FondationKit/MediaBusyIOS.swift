#if os(iOS)
import SwiftUI
import UIKit

/// iOS `useMediaActions` (state/mediaActions.ts) : un seul travail média à la fois par média
/// (`busy` = "save-to-library" | "share"). Les titres du menu deviennent "Saving video…",
/// "Saving image…" ou "Opening share sheet…" et les actions sont désactivées tant que le travail dure.
/// Réglage de test `FONDATION_MEDIA_DELAY_MS` (UserDefaults, défaut 0) : allonge le travail pour la capture.
@MainActor @Observable
public final class MediaBusy {
    public enum Job: Equatable { case saveToLibrary, share }

    public static let shared = MediaBusy()
    public private(set) var jobs: [String: Job] = [:]

    public func job(_ url: URL) -> Job? { jobs[url.absoluteString] }

    private static func testDelay() async {
        let ms = UserDefaults.standard.integer(forKey: "FONDATION_MEDIA_DELAY_MS")
        if ms > 0 { try? await Task.sleep(for: .milliseconds(ms)) }
    }

    private static func read(_ url: URL) async -> Data? {
        await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url) }.value
    }

    /// mediaActions.ts saveToLibrary : lit le média, l'ajoute à Photos, puis "Saved".
    public func saveToLibrary(_ url: URL, isVideo: Bool, image: UIImage? = nil) {
        let key = url.absoluteString
        guard jobs[key] == nil else { return }
        jobs[key] = .saveToLibrary
        Task { @MainActor in
            await Self.testDelay()
            if !isVideo, let image, let png = image.pngData() {
                await MediaLibrarySaver.perform(data: png, isVideo: false, filename: "image.png")
            } else {
                let data = await Self.read(url) ?? Data()
                await MediaLibrarySaver.perform(data: data, isVideo: isVideo, filename: url.lastPathComponent)
            }
            jobs[key] = nil
        }
    }

    /// mediaActions.ts share : prépare le fichier puis ouvre la feuille de partage système.
    /// `data` : octets déjà chargés (image lue sur l'hôte, absente du téléphone), partagés sous `name`.
    public func share(_ url: URL, data preloaded: Data? = nil, name: String? = nil) {
        let key = url.absoluteString
        guard jobs[key] == nil else { return }
        jobs[key] = .share
        Task { @MainActor in
            await Self.testDelay()
            var item: Any = url
            let onDevice = url.isFileURL && FileManager.default.fileExists(atPath: url.path)
            var bytes = preloaded
            if bytes == nil, !url.isFileURL { bytes = await Self.read(url) }
            if !onDevice, let data = bytes {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
                let fallback = url.lastPathComponent.isEmpty ? "media" : url.lastPathComponent
                let file = tmp.appendingPathComponent(name ?? fallback)
                if (try? data.write(to: file)) != nil { item = file }
            }
            jobs[key] = nil
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            guard var top = scene?.keyWindow?.rootViewController else { return }
            while let p = top.presentedViewController { top = p }
            let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = top.view
            top.present(sheet, animated: true)
        }
    }
}
#endif
