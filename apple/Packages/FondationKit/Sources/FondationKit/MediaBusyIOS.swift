#if os(iOS)
import SwiftUI
import UIKit

/// T3 iOS `useMediaActions` (state/mediaActions.ts) : un seul travail média à la fois par média
/// (`busy` = "save-to-library" | "share"). Les titres du menu deviennent "Saving video…",
/// "Saving image…" ou "Opening share sheet…" et les actions sont désactivées tant que le travail dure ;
/// `saved` alimente le bouton "Saved" du lecteur vidéo (MediaVideoPlayer.tsx).
/// Réglage de test `FONDATION_MEDIA_DELAY_MS` (UserDefaults, défaut 0) : allonge le travail pour la capture.
@MainActor @Observable
public final class MediaBusy {
    public enum Job: Equatable { case saveToLibrary, share }

    public static let shared = MediaBusy()
    public private(set) var jobs: [String: Job] = [:]
    public private(set) var saved: Set<String> = []

    public func job(_ url: URL) -> Job? { jobs[url.absoluteString] }
    public func isSaved(_ url: URL) -> Bool { saved.contains(url.absoluteString) }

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
            let ok: Bool
            if !isVideo, let image, let png = image.pngData() {
                ok = await MediaLibrarySaver.perform(data: png, isVideo: false, filename: "image.png")
            } else {
                let data = await Self.read(url) ?? Data()
                ok = await MediaLibrarySaver.perform(data: data, isVideo: isVideo, filename: url.lastPathComponent)
            }
            jobs[key] = nil
            if ok { saved.insert(key) }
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

/// Bouton "Save" sous une vidéo (MediaVideoPlayer.tsx VideoActionBar) : Save, Saving… (indicateur), Saved.
struct MediaVideoSaveButton: View {
    let url: URL
    private var busy: MediaBusy { MediaBusy.shared }

    var body: some View {
        let saving = busy.job(url) == .saveToLibrary
        let saved = busy.isSaved(url)
        Button { busy.saveToLibrary(url, isVideo: true) } label: {
            HStack(spacing: 6) {
                if saving {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: saved ? "checkmark" : "tray.and.arrow.down").font(.system(size: 12))
                }
                Text(saving ? "Saving…" : saved ? "Saved" : "Save")
                    .font(.system(size: 12, weight: .medium)).lineLimit(1)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.secondary.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.2)))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy.job(url) != nil)
        .accessibilityLabel(saved ? "Saved to Photos" : saving ? "Saving video…" : "Save video")
        .accessibilityAddTraits(saving ? .updatesFrequently : [])
    }
}
#endif
