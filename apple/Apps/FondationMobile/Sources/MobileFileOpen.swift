import Foundation
import Observation

// [wave19] T3 ThreadFeed.tsx onFileContextMenuAction « open-skill » (View instructions) et « Open in file
// viewer » : ouvre l'écran du fichier (ThreadFile) sur ce chemin. Le panneau Files du fil prend le chemin
// en attente à son ouverture.

@MainActor @Observable
final class MobileWave19FileOpen {
    static let shared = MobileWave19FileOpen()
    private(set) var pending: String?

    static func open(_ relativePath: String) {
        shared.pending = relativePath
        NotificationCenter.default.post(name: .mobilePaletteCommand, object: "files")
    }

    func take() -> String? {
        defer { pending = nil }
        return pending
    }
}
