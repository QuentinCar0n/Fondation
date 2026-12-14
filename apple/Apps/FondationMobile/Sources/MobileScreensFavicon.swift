import FondationKit
import SwiftUI
import UIKit

// [ios-screens] T3 iOS components/ProjectFavicon.tsx : le favicon du projet remplace le monogramme quand le
// projet en a un (libellé d'accessibilité "<projet> favicon"). Source : GET /api/projects/<id>/favicon
// (crates/fondation-remote/src/screens_extras.rs). Sans favicon, ou s'il est en SVG (UIImage ne le lit
// pas), le monogramme reste.

@MainActor @Observable
final class MobileScreensFavicons {
    static let shared = MobileScreensFavicons()
    /// Démon courant ; posé par la racine (MobileNativeRoot).
    var base: URL? { didSet { if oldValue != base { images = [:]; missing = []; inFlight = [] } } }
    private(set) var images: [String: UIImage] = [:]
    private var missing: Set<String> = []
    private var inFlight: Set<String> = []

    func image(for projectId: String) -> UIImage? {
        if let img = images[projectId] { return img }
        load(projectId)
        return nil
    }

    private func load(_ id: String) {
        guard let base, !missing.contains(id), !inFlight.contains(id) else { return }
        inFlight.insert(id)
        let url = base.appendingPathComponent("api/projects").appendingPathComponent(id).appendingPathComponent("favicon")
        Task { @MainActor in
            defer { inFlight.remove(id) }
            guard let (data, resp) = try? await URLSession.shared.data(from: url),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  !(http.value(forHTTPHeaderField: "Content-Type") ?? "").contains("svg"),
                  let img = UIImage(data: data) else { missing.insert(id); return }
            images[id] = img
        }
    }
}

/// Icône de projet : favicon s'il existe, sinon le monogramme coloré.
struct MobileScreensProjectIcon: View {
    let projectId: String?
    let name: String
    var size: CGFloat = 14
    @State private var favicons = MobileScreensFavicons.shared

    var body: some View {
        if let projectId, let img = favicons.image(for: projectId) {
            Image(uiImage: img)
                .resizable().interpolation(.high).scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.16, style: .continuous))
                .accessibilityLabel("\(name) favicon")
        } else {
            MobileProjectBadge(name: name, size: size)
        }
    }
}
