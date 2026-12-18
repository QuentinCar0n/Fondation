import Foundation
import ImageIO
import Observation
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

// Icônes de projet, partagées par le Mac et l'iPhone.
// 1. L'icône que le projet fournit déjà (icône d'app Xcode, favicon, logo), trouvée par le démon :
//    GET /api/projects/<id>/icon (crates/fondation-remote/src/project_icon.rs), avec ETag.
// 2. Sinon une icône générée depuis le nom : carré arrondi en dégradé et symbole SF, stable d'un
//    lancement à l'autre (hachage FNV-1a du nom, jamais `hashValue` qui change à chaque lancement).
// Les images sont gardées en mémoire et sur disque (Caches/fondation-project-icons), réduites une
// fois à 256 px : nettes jusqu'à 128 pt en Retina, sans garder un PNG de 1024 px par projet en mémoire.

@MainActor @Observable
public final class ProjectIconStore {
    public static let shared = ProjectIconStore()

    /// Démon courant : les icônes d'un autre démon ne sont jamais montrées.
    public private(set) var base: URL?
    /// Nom → identifiant, pour les badges qui ne connaissent que le nom.
    private var idsByName: [String: String] = [:]
    private(set) var images: [String: CGImage] = [:]
    @ObservationIgnored private var missing: Set<String> = []
    @ObservationIgnored private var inFlight: Set<String> = []
    /// Revalidés auprès du démon pendant cette session (une fois suffit).
    @ObservationIgnored private var revalidated: Set<String> = []

    /// Taille maximale gardée (pixels).
    nonisolated static let maxPixels = 256

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    public init() {}

    /// Appelé à chaque nouvel instantané du shell : démon et projets connus.
    public func sync(base: URL, projects: [Project]) {
        if base.absoluteString != self.base?.absoluteString {
            self.base = base
            images = [:]
            missing = []
            inFlight = []
            revalidated = []
        }
        var map: [String: String] = [:]
        for p in projects { map[p.name] = p.id }
        if map != idsByName { idsByName = map }
    }

    public func projectId(forName name: String) -> String? { idsByName[name] }

    /// Image détectée du projet, ou nil. Lecture seule : sûr dans le `body` d'une vue.
    public func image(projectId: String?, name: String) -> CGImage? {
        guard let id = projectId ?? idsByName[name] else { return nil }
        return images[id]
    }

    /// Lance la lecture (disque puis démon) ; à appeler hors du `body` (`.task`).
    public func request(projectId: String?, name: String) {
        guard let id = projectId ?? idsByName[name] else { return }
        if images[id] != nil { revalidate(id) } else { load(id) }
    }

    /// Oublie l'icône d'un projet (par exemple après un changement de dossier).
    public func invalidate(projectId: String) {
        images[projectId] = nil
        missing.remove(projectId)
        revalidated.remove(projectId)
        if let dir = cacheDir { try? FileManager.default.removeItem(at: Self.file(dir, projectId, "img")) }
    }

    // MARK: Chargement

    private var cacheDir: URL? {
        guard let base else { return nil }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let key = base.absoluteString.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return caches.appendingPathComponent("fondation-project-icons").appendingPathComponent(String(key))
    }

    nonisolated private static func file(_ dir: URL, _ id: String, _ ext: String) -> URL {
        let safe = id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }
        return dir.appendingPathComponent(String(safe)).appendingPathExtension(ext)
    }

    private func load(_ id: String) {
        guard !missing.contains(id), !inFlight.contains(id) else { return }
        // Disque d'abord : l'icône est là dès le premier rendu, puis revalidée par ETag.
        if let dir = cacheDir,
           let data = try? Data(contentsOf: Self.file(dir, id, "img")),
           let img = Self.decode(data) {
            images[id] = img
            revalidate(id)
            return
        }
        fetch(id, etag: nil)
    }

    private func revalidate(_ id: String) {
        guard !revalidated.contains(id), !inFlight.contains(id) else { return }
        let etag = cacheDir.flatMap { try? String(contentsOf: Self.file($0, id, "etag"), encoding: .utf8) }
        fetch(id, etag: etag)
    }

    private func fetch(_ id: String, etag: String?) {
        guard let base else { return }
        inFlight.insert(id)
        revalidated.insert(id)
        var req = URLRequest(url: base.appendingPathComponent("api/projects").appendingPathComponent(id).appendingPathComponent("icon"))
        if let etag, !etag.isEmpty { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let dir = cacheDir
        let requestedBase = base
        Task { @MainActor in
            defer { inFlight.remove(id) }
            let result = try? await DaemonClient.shared.data(for: req, via: session)
            guard requestedBase.absoluteString == self.base?.absoluteString else { return }
            guard let (data, resp) = result, let http = resp as? HTTPURLResponse else {
                // Démon injoignable : on garde ce qu'on a, sans le marquer absent.
                if images[id] == nil { missing.insert(id) }
                return
            }
            switch http.statusCode {
            case 304:
                return
            case 200:
                guard let img = Self.decode(data) else {
                    images[id] = nil
                    missing.insert(id)
                    return
                }
                images[id] = img
                if let dir {
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try? data.write(to: Self.file(dir, id, "img"), options: .atomic)
                    try? (http.value(forHTTPHeaderField: "ETag") ?? "")
                        .write(to: Self.file(dir, id, "etag"), atomically: true, encoding: .utf8)
                }
            default:
                // 404 : le projet n'a pas d'icône, l'icône générée prend le relais.
                images[id] = nil
                missing.insert(id)
                if let dir {
                    try? FileManager.default.removeItem(at: Self.file(dir, id, "img"))
                    try? FileManager.default.removeItem(at: Self.file(dir, id, "etag"))
                }
            }
        }
    }

    /// PNG, ICO, JPEG via ImageIO (le plus grand calque d'un ICO), SVG via AppKit sur le Mac.
    /// Réduit à `maxPixels` de côté au plus.
    nonisolated static func decode(_ data: Data) -> CGImage? {
        if let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0 {
            var bestIndex = 0
            var bestWidth = 0
            for i in 0..<CGImageSourceGetCount(src) {
                let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
                let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
                if w > bestWidth { bestWidth = w; bestIndex = i }
            }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let img = CGImageSourceCreateThumbnailAtIndex(src, bestIndex, opts as CFDictionary) {
                return trimTransparentMargins(img)
            }
        }
        #if canImport(AppKit)
        if let ns = NSImage(data: data) {
            var rect = CGRect(x: 0, y: 0, width: maxPixels, height: maxPixels)
            return ns.cgImage(forProposedRect: &rect, context: nil, hints: nil).map(trimTransparentMargins)
        }
        #endif
        return nil
    }
}

extension ProjectIconStore {
    /// Les icônes d'app macOS ont environ 10 % de marge transparente : à 16 pt elles paraissent minuscules
    /// à côté des autres. On rogne au carré qui contient les pixels visibles (centré), si la marge vaut la peine.
    nonisolated static func trimTransparentMargins(_ img: CGImage) -> CGImage {
        let w = img.width, h = img.height
        guard w > 8, h > 8, w <= 1024, h <= 1024,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return img }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w where px[(y * w + x) * 4 + 3] > 24 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return img }
        let side = max(maxX - minX + 1, maxY - minY + 1)
        // Moins de 6 % de marge : rien à gagner.
        guard Double(side) < Double(min(w, h)) * 0.94 else { return img }
        let cx = (minX + maxX + 1) / 2, cy = (minY + maxY + 1) / 2
        let ox = max(0, min(w - side, cx - side / 2)), oy = max(0, min(h - side, cy - side / 2))
        // La ligne 0 du tampon est le haut de l'image, comme l'origine de `cropping(to:)`.
        return ctx.makeImage()?.cropping(to: CGRect(x: ox, y: oy, width: side, height: side)) ?? img
    }
}

// MARK: Icône générée

/// Icône dessinée depuis le nom du projet : dégradé et symbole tirés d'un hachage stable du nom.
public struct GeneratedProjectIcon: View {
    let name: String
    var size: CGFloat

    public init(name: String, size: CGFloat) {
        self.name = name
        self.size = size
    }

    public var body: some View {
        let style = ProjectIconStyle(name: name)
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        ZStack {
            shape.fill(LinearGradient(colors: [style.top, style.bottom], startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: style.symbol)
                .resizable()
                .fontWeight(.semibold)
                .scaledToFit()
                .frame(width: size * 0.54, height: size * 0.54)
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(size >= 20 ? 0.18 : 0), radius: size * 0.03, y: size * 0.02)
        }
        .frame(width: size, height: size)
        // Liseré clair : le carré reste lisible sur un fond sombre de la même teinte.
        .overlay(shape.strokeBorder(.white.opacity(0.16), lineWidth: max(0.5, size * 0.03)))
        .accessibilityHidden(true)
    }
}

/// Teintes et symbole d'une icône générée, stables pour un nom donné.
public struct ProjectIconStyle: Equatable, Sendable {
    /// Index dans `gradients`.
    public let paletteIndex: Int
    public let symbol: String

    public var top: Color { Self.color(Self.gradients[paletteIndex].0) }
    public var bottom: Color { Self.color(Self.gradients[paletteIndex].1) }

    public init(name: String) {
        let h = Self.mix(Self.fnv1a(name.lowercased()))
        paletteIndex = Int(h % UInt64(Self.gradients.count))
        symbol = Self.keywordSymbol(name) ?? Self.fallbackSymbols[Int((h >> 32) % UInt64(Self.fallbackSymbols.count))]
    }

    /// Dégradés (haut, bas) assez foncés pour un glyphe blanc lisible, sur fond clair comme sombre.
    /// Pas de jaune ni de vert clair : le blanc n'y ressort pas.
    static let gradients: [(UInt32, UInt32)] = [
        (0x6366F1, 0x4338CA), (0x3B82F6, 0x1D4ED8), (0x0EA5E9, 0x0369A1), (0x06B6D4, 0x0E7490),
        (0x14B8A6, 0x0F766E), (0x10B981, 0x047857), (0x22C55E, 0x15803D), (0xF59E0B, 0xB45309),
        (0xF97316, 0xC2410C), (0xEF4444, 0xB91C1C), (0xF43F5E, 0xBE123C), (0xEC4899, 0xBE185D),
        (0xD946EF, 0xA21CAF), (0xA855F7, 0x7E22CE), (0x8B5CF6, 0x6D28D9), (0x64748B, 0x334155),
    ]

    static func color(_ rgb: UInt32) -> Color {
        Color(.sRGB, red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }

    /// Finaliseur splitmix64 : répartit les bits de FNV, sinon des noms voisins tombent sur la même teinte.
    static func mix(_ x: UInt64) -> UInt64 {
        var z = x &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// FNV-1a 64 bits : identique d'un lancement et d'une plateforme à l'autre.
    public static func fnv1a(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01B3 }
        return h
    }

    static let fallbackSymbols = [
        "cube.fill", "shippingbox.fill", "bolt.fill", "leaf.fill", "star.fill", "flame.fill", "hexagon.fill",
        "diamond.fill", "atom", "puzzlepiece.fill", "paperplane.fill", "mountain.2.fill", "drop.fill",
        "moon.stars.fill", "seal.fill", "circle.hexagongrid.fill",
    ]

    /// Mots du nom → symbole. Mots courts comparés en entier, les autres par préfixe.
    static let keywords: [(words: [String], symbol: String)] = [
        (["ios", "iphone", "mobile", "ipad"], "iphone"),
        (["mac", "macos", "desktop"], "macwindow"),
        (["web", "site", "www", "frontend", "landing"], "globe"),
        (["api", "server", "backend", "daemon", "service"], "server.rack"),
        (["health", "fit", "wellness", "medical", "care"], "heart.fill"),
        (["doc", "docs", "note", "notes", "wiki", "blog", "book"], "book.closed.fill"),
        (["game", "games", "play"], "gamecontroller.fill"),
        (["data", "db", "sql", "database", "analytics"], "cylinder.split.1x2.fill"),
        (["ai", "ml", "agent", "llm", "bot", "gpt", "model"], "sparkles"),
        (["cli", "shell", "term", "terminal", "script", "scripts"], "terminal.fill"),
        (["design", "ui", "ux", "art", "theme"], "paintpalette.fill"),
        (["house", "home", "drive", "map", "maps", "geo"], "house.fill"),
        (["music", "audio", "sound", "voice", "podcast"], "music.note"),
        (["photo", "image", "camera", "video", "media"], "camera.fill"),
        (["chat", "message", "messages", "mail", "inbox"], "bubble.left.fill"),
        (["test", "tests", "lab", "labs", "experiment"], "flask.fill"),
        (["infra", "cloud", "deploy", "ops", "devops", "k8s"], "cloud.fill"),
        (["finance", "pay", "money", "bank", "billing", "shop", "store"], "creditcard.fill"),
        (["auth", "security", "pass", "vault", "secret", "lock"], "lock.fill"),
        (["os", "kernel", "system", "core", "fondation", "foundation"], "square.stack.3d.up.fill"),
    ]

    static func words(_ name: String) -> [String] {
        // Coupe aussi les mots collés en camelCase (« FondationMac » → fondation, mac).
        var out: [String] = []
        var cur = ""
        var prevLower = false
        for ch in name {
            if !(ch.isLetter || ch.isNumber) {
                if !cur.isEmpty { out.append(cur) }
                cur = ""; prevLower = false
                continue
            }
            if ch.isUppercase && prevLower, !cur.isEmpty { out.append(cur); cur = "" }
            cur.append(ch)
            prevLower = ch.isLowercase
        }
        if !cur.isEmpty { out.append(cur) }
        return out.map { $0.lowercased() }
    }

    static func keywordSymbol(_ name: String) -> String? {
        let ws = words(name)
        for (keys, symbol) in keywords {
            for w in ws {
                for k in keys where k.count <= 3 ? w == k : w.hasPrefix(k) {
                    return symbol
                }
            }
        }
        return nil
    }
}

// MARK: Vue

/// Icône d'un projet : celle du projet si le démon en a trouvé une, sinon l'icône générée.
public struct ProjectIconView: View {
    let projectId: String?
    let name: String
    var size: CGFloat
    @State private var store = ProjectIconStore.shared

    public init(projectId: String? = nil, name: String, size: CGFloat) {
        self.projectId = projectId
        self.name = name
        self.size = size
    }

    @ViewBuilder private var content: some View {
        if (projectId ?? store.projectId(forName: name)) == Project.noProjectId {
            // « No project » : le carré pointillé habituel, jamais une icône générée.
            RoundedRectangle(cornerRadius: size * 0.2, style: .continuous)
                .strokeBorder(.secondary, style: StrokeStyle(lineWidth: max(1, size * 0.08), dash: [max(1.5, size * 0.13), max(1.5, size * 0.13)]))
                .padding(size * 0.08)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else if let img = store.image(projectId: projectId, name: name) {
            Image(decorative: img, scale: 1)
                .resizable()
                .interpolation(.high)
                .antialiased(true)
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                .accessibilityLabel("\(name) icon")
        } else {
            GeneratedProjectIcon(name: name, size: size)
        }
    }

    public var body: some View {
        content
            .task(id: "\(store.base?.absoluteString ?? "")|\(projectId ?? store.projectId(forName: name) ?? name)") {
                store.request(projectId: projectId, name: name)
            }
    }
}
