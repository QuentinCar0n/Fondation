#if os(iOS)
import Photos
import UIKit

/// iOS `saveToLibrary` (state/mediaActions.ts) : enregistre une image ou une vidéo dans Photos
/// (accès en ajout seul), vibration de succès et annonce VoiceOver "Saved to Photos" ; échec = alerte
/// "Could not save image" / "Could not save video" avec la raison, sinon "Try again.".
@MainActor
public enum MediaLibrarySaver {
    public static func save(data: Data, isVideo: Bool, filename: String) {
        Task { @MainActor in _ = await perform(data: data, isVideo: isVideo, filename: filename) }
    }

    /// Variante attendue : vrai si le média est dans Photos (sert à l'état "Saving…" puis "Saved").
    @discardableResult
    public static func perform(data: Data, isVideo: Bool, filename: String) async -> Bool {
        do {
            try await write(data: data, isVideo: isVideo, filename: filename)
            Haptics.success()
            UIAccessibility.post(notification: .announcement, argument: "Saved to Photos")
            // ThreadFeed.tsx : toast "Saved to Photos" en haut de l'écran (iOS seulement).
            toast("Saved to Photos")
            return true
        } catch {
            alert(title: isVideo ? "Could not save video" : "Could not save image",
                  message: (error as? LocalizedError)?.errorDescription ?? "Try again.")
            return false
        }
    }

    /// Files already on this device, of any size: Photos reads them from the disk (#29).
    @discardableResult
    static func perform(files: [(url: URL, isVideo: Bool, filename: String)], failure: String) async -> Bool {
        do {
            try await allow()
            try await PHPhotoLibrary.shared().performChanges(creation(files))
            Haptics.success()
            UIAccessibility.post(notification: .announcement, argument: "Saved to Photos")
            toast("Saved to Photos")
            return true
        } catch {
            alert(title: failure, message: (error as? LocalizedError)?.errorDescription ?? "Try again.")
            return false
        }
    }

    public static func save(image: UIImage) {
        guard let data = image.pngData() else {
            alert(title: "Could not save image", message: "Try again.")
            return
        }
        save(data: data, isVideo: false, filename: "image.png")
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private static func allow() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw Failure(errorDescription: "Allow Photos access in Settings to save media.")
        }
    }

    private static func write(data: Data, isVideo: Bool, filename: String) async throws {
        try await allow()
        let ext = (filename as NSString).pathExtension
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext.isEmpty ? (isVideo ? "mp4" : "png") : ext)
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try await PHPhotoLibrary.shared().performChanges(creation([(url: tmp, isVideo: isVideo, filename: filename)]))
    }

    /// Bloc exécuté par Photos sur sa propre file : hors MainActor, sinon contrôle d'isolement fatal.
    private nonisolated static func creation(_ files: [(url: URL, isVideo: Bool, filename: String)]) -> @Sendable () -> Void {
        {
            for file in files {
                let req = PHAssetCreationRequest.forAsset()
                let opts = PHAssetResourceCreationOptions()
                opts.originalFilename = file.filename
                req.addResource(with: file.isVideo ? .video : .photo, fileURL: file.url, options: opts)
            }
        }
    }

    private static func toast(_ message: String) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let window = scene?.keyWindow else { return }
        let label = PaddedLabel()
        label.text = message
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = .white
        label.backgroundColor = UIColor(white: 0.16, alpha: 0.96)
        label.layer.cornerRadius = 14
        label.layer.masksToBounds = true
        label.accessibilityIdentifier = "fondation.toast"
        label.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 8),
            label.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: window.leadingAnchor, constant: 12),
        ])
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            UIView.animate(withDuration: 0.2, animations: { label.alpha = 0 }) { _ in label.removeFromSuperview() }
        }
    }

    private final class PaddedLabel: UILabel {
        override var intrinsicContentSize: CGSize {
            let s = super.intrinsicContentSize
            return CGSize(width: s.width + 28, height: s.height + 16)
        }
        override func drawText(in rect: CGRect) { super.drawText(in: rect.insetBy(dx: 14, dy: 8)) }
    }

    static func alert(title: String, message: String) {
        let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard var top = scene?.keyWindow?.rootViewController else { return }
        while let p = top.presentedViewController { top = p }
        top.present(a, animated: true)
    }
}
#endif
