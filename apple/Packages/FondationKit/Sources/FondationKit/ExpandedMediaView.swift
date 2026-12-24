import SwiftUI

public extension Notification.Name {
    /// Objet : String (URL du média). "Preview media" d'un lien de fichier : ouvre l'aperçu agrandi.
    static let fondationPreviewMedia = Notification.Name("fondation.media.preview")
}

/// The images of a message: the viewer goes from one to the next, and each one closes into its own place.
struct MarkdownMediaGallery: Equatable {
    struct Entry: Hashable { let alt: String; let url: String }
    /// Tells apart two messages that show the same images.
    var message: Namespace.ID?
    var entries: [Entry] = []
}

extension EnvironmentValues {
    @Entry var markdownMediaGallery = MarkdownMediaGallery()
}

/// URL d'un média Markdown : http(s), file, data, ou chemin absolu.
enum MarkdownMediaURL {
    static func resolve(_ raw: String) -> URL? {
        if raw.hasPrefix("/") { return URL(fileURLWithPath: raw) }
        guard let u = URL(string: raw), let scheme = u.scheme?.lowercased(),
              ["http", "https", "file", "data"].contains(scheme) else { return nil }
        return u
    }

    static func isVideo(_ url: URL) -> Bool {
        ["mp4", "mov", "m4v", "webm"].contains(url.pathExtension.lowercased())
    }
}

/// Présente l'aperçu agrandi demandé par "Preview media" (lien de fichier d'une réponse).
public struct MediaPreviewHost: ViewModifier {
    let enabled: Bool
    @State private var item: MediaPreviewItem?

    public init(enabled: Bool = true) { self.enabled = enabled }

    public func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .fondationPreviewMedia)) { note in
                guard enabled, let raw = note.object as? String else { return }
                item = MediaPreviewItem(urls: [raw], index: 0)
            }
            #if os(macOS)
            .sheet(item: $item) { it in
                ExpandedMediaView(urls: it.urls, index: it.index, alt: "") { item = nil }
                    .frame(minWidth: 720, minHeight: 520)
            }
            #endif
    }
}

struct MediaPreviewItem: Identifiable {
    let id = UUID()
    let urls: [String]
    let index: Int
}

#if os(macOS)
/// Aperçu agrandi (`ExpandedImageDialog` + `ImageAnnotationOverlay`) : Previous / Next media,
/// Draw on image (Draw, Arrow, Text, Erase ; couleurs ; Undo ; Cancel drawing ; Done), Add to chat,
/// Close image preview. Les vues "Show extracted text / accessibility JSON / screenshot" ne
/// concernent que les captures de fenêtre qui portent ces métadonnées ; une image Markdown n'en a pas.
struct ExpandedMediaView: View {
    let urls: [String]
    @State var index: Int
    let alt: String
    /// Démon qui sert les images de l'hôte quand le Mac ne peut pas lire le fichier lui-même.
    let host: MarkdownMediaHost?
    let onClose: () -> Void

    @State private var image: NSImage?
    @State private var failed = false
    @State private var drawing = false
    @State private var tool: AnnotationTool = .draw
    @State private var color: AnnotationColor = .red
    @State private var strokes: [AnnotationStroke] = []
    @State private var current: AnnotationStroke?
    @State private var textAt: CGPoint?
    @State private var textDraft = ""
    /// Fichier PNG de l'image annotée (après Done), joint par "Add to chat".
    @State private var annotatedFile: URL?

    init(urls: [String], index: Int, alt: String, host: MarkdownMediaHost? = nil, drawing: Bool = false, onClose: @escaping () -> Void) {
        self.urls = urls
        _index = State(initialValue: max(0, min(index, urls.count - 1)))
        self.alt = alt
        self.host = host
        _drawing = State(initialValue: drawing)
        self.onClose = onClose
    }

    private var url: URL? { urls.indices.contains(index) ? MarkdownMediaURL.resolve(urls[index]) : nil }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            ZStack {
                Color.black
                if let image {
                    canvas(image)
                } else if failed {
                    Text("This image could not be loaded.").foregroundStyle(.secondary)
                } else {
                    ProgressView().accessibilityLabel("Loading image")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Expanded image preview")
            if drawing { drawingBar; Divider() }
        }
        .task(id: index) { await load() }
        .onKeyPress(.leftArrow) { guard !drawing, index > 0 else { return .ignored }; index -= 1; return .handled }
        .onKeyPress(.rightArrow) { guard !drawing, index < urls.count - 1 else { return .ignored }; index += 1; return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "datfDATE"), phases: .down) { press in
            guard drawing, textAt == nil else { return .ignored }
            switch press.characters.lowercased() {
            case "d": tool = .draw
            case "a": tool = .arrow
            case "t": tool = .text
            case "e": tool = .erase
            default: return .ignored
            }
            return .handled
        }
        .onExitCommand { if drawing { cancelDrawing() } else { onClose() } }
    }

    // ── Barre du haut ──

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(alt.isEmpty ? (url?.lastPathComponent ?? "Preview") : alt)
                .textFont(13, weight: .semibold).lineLimit(1)
            if urls.count > 1 {
                Text("\(index + 1) of \(urls.count)").textFont(12).foregroundStyle(.secondary)
            }
            Spacer()
            if urls.count > 1 {
                iconButton("chevron.left", "Previous media") { index -= 1 }.disabled(index == 0 || drawing)
                iconButton("chevron.right", "Next media") { index += 1 }.disabled(index >= urls.count - 1 || drawing)
            }
            iconButton("pencil.tip", "Draw on image") { drawing = true }.disabled(image == nil || drawing)
            iconButton("plus.bubble", "Add to chat") { addToChat() }.disabled(image == nil || drawing)
            iconButton("xmark", "Close image preview") { onClose() }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func iconButton(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 22, height: 22) }
            .buttonStyle(.borderless)
            .help(label)
            .accessibilityLabel(label)
    }

    // ── Barre de dessin ──

    private var drawingBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(AnnotationTool.allCases) { t in
                    Button { tool = t } label: {
                        Label(t.title, systemImage: t.icon).labelStyle(.titleAndIcon).textFont(12)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(tool == t ? FStyle.accentAuto.opacity(0.25) : .clear))
                    }
                    .buttonStyle(.plain)
                    .help(t.help)
                    .accessibilityLabel(t.title)
                    .accessibilityHint(t.help)
                    .accessibilityAddTraits(tool == t ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Drawing tool")
            Divider().frame(height: 18)
            HStack(spacing: 4) {
                ForEach(AnnotationColor.allCases) { c in
                    Button { color = c } label: {
                        Circle().fill(c.color).frame(width: 16, height: 16)
                            .overlay(Circle().stroke(Color.primary.opacity(color == c ? 0.9 : 0.25), lineWidth: color == c ? 2 : 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(c.title)
                    .accessibilityAddTraits(color == c ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Stroke color")
            Spacer()
            Button("Undo") { if !strokes.isEmpty { strokes.removeLast() } }
                .disabled(strokes.isEmpty)
                .keyboardShortcut("z", modifiers: .command)
            Button("Cancel drawing") { cancelDrawing() }
            Button("Done") { finishDrawing() }.fAccentProminentButton(glass: false)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    // ── Image + calque d'annotation ──

    private func canvas(_ img: NSImage) -> some View {
        Image(nsImage: img)
            .resizable()
            .scaledToFit()
            .overlay {
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        AnnotationLayer(strokes: strokes + (current.map { [$0] } ?? []), size: geo.size)
                        if let p = textAt {
                            TextField("Text label", text: $textDraft)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 180)
                                .position(x: p.x * geo.size.width + 90, y: p.y * geo.size.height)
                                .onSubmit { commitText() }
                                .accessibilityLabel("Text label")
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(drawing ? drawGesture(geo.size) : nil)
                }
            }
            .padding(16)
    }

    private func drawGesture(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let p = CGPoint(x: v.location.x / max(size.width, 1), y: v.location.y / max(size.height, 1))
                let start = CGPoint(x: v.startLocation.x / max(size.width, 1), y: v.startLocation.y / max(size.height, 1))
                switch tool {
                case .draw:
                    if current == nil { current = AnnotationStroke(tool: .draw, color: color, points: [start]) }
                    current?.points.append(p)
                case .arrow:
                    current = AnnotationStroke(tool: .arrow, color: color, points: [start, p])
                case .text, .erase: break
                }
            }
            .onEnded { v in
                let p = CGPoint(x: v.location.x / max(size.width, 1), y: v.location.y / max(size.height, 1))
                switch tool {
                case .draw, .arrow:
                    if let c = current { strokes.append(c) }
                    current = nil
                case .text:
                    if textAt != nil { commitText() }
                    textAt = p
                    textDraft = ""
                case .erase:
                    if let i = AnnotationStroke.nearest(to: p, in: strokes, aspect: size) { strokes.remove(at: i) }
                }
            }
    }

    private func commitText() {
        guard let p = textAt else { return }
        let t = textDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { strokes.append(AnnotationStroke(tool: .text, color: color, points: [p], text: t)) }
        textAt = nil
        textDraft = ""
    }

    private func cancelDrawing() {
        strokes = []
        current = nil
        textAt = nil
        drawing = false
    }

    /// Done : l'image annotée remplace l'image affichée et devient le fichier joint par "Add to chat".
    private func finishDrawing() {
        commitText()
        guard let img = image else { drawing = false; return }
        if !strokes.isEmpty, let out = AnnotationStroke.render(img, strokes: strokes) {
            image = out
            if let data = out.pngData {
                let file = FileManager.default.temporaryDirectory
                    .appendingPathComponent("annotated-\(UUID().uuidString.prefix(8)).png")
                if (try? data.write(to: file)) != nil { annotatedFile = file }
            }
        }
        strokes = []
        drawing = false
    }

    private func addToChat() {
        if let annotatedFile {
            FileLinkCommands.post(.addToChat, path: annotatedFile.path)
        } else if let url, url.isFileURL {
            FileLinkCommands.post(.addToChat, path: url.path)
        } else if let image, let data = image.pngData {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("image-\(UUID().uuidString.prefix(8)).png")
            if (try? data.write(to: file)) != nil { FileLinkCommands.post(.addToChat, path: file.path) }
        }
        onClose()
    }

    private func load() async {
        image = nil
        failed = false
        annotatedFile = nil
        strokes = []
        guard urls.indices.contains(index), let source = MarkdownMediaSource.of(urls[index]) else { failed = true; return }
        // La vignette déjà affichée sert d'aperçu immédiat, l'image entière la remplace.
        if let thumb = MarkdownImageLoader.shared.cached(source, host: host, width: MarkdownImageTile.requestWidth) {
            image = NSImage(cgImage: thumb.cgImage, size: .zero)
        }
        do {
            let meta = try await MarkdownImageLoader.shared.meta(source, host: host)
            let full = try await MarkdownImageLoader.shared.image(source, host: host, width: nil, meta: meta)
            image = NSImage(cgImage: full.cgImage, size: .zero)
        } catch {
            if image == nil, !Task.isCancelled { failed = true }
        }
    }
}

enum AnnotationTool: String, CaseIterable, Identifiable {
    case draw, arrow, text, erase
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .draw: "scribble"
        case .arrow: "arrow.up.right"
        case .text: "textformat"
        case .erase: "eraser"
        }
    }
    var help: String {
        switch self {
        case .draw: "Draw freehand (D)"
        case .arrow: "Draw an arrow (A)"
        case .text: "Add a text label (T)"
        case .erase: "Erase a stroke (E)"
        }
    }
}

enum AnnotationColor: String, CaseIterable, Identifiable {
    case red, orange, green, black, white
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var color: Color {
        switch self {
        case .red: Color(red: 0.94, green: 0.27, blue: 0.27)
        case .orange: Color(red: 0.98, green: 0.57, blue: 0.13)
        case .green: Color(red: 0.13, green: 0.77, blue: 0.37)
        case .black: .black
        case .white: .white
        }
    }
}

/// Trait d'annotation, coordonnées normalisées (0…1) dans l'image.
struct AnnotationStroke: Identifiable {
    let id = UUID()
    var tool: AnnotationTool
    var color: AnnotationColor
    var points: [CGPoint]
    var text: String = ""

    static func nearest(to p: CGPoint, in strokes: [AnnotationStroke], aspect: CGSize) -> Int? {
        var best: (Int, CGFloat)?
        for (i, s) in strokes.enumerated() {
            for q in s.points {
                let d = hypot((q.x - p.x) * aspect.width, (q.y - p.y) * aspect.height)
                if d < 24, d < (best?.1 ?? .infinity) { best = (i, d) }
            }
        }
        return best?.0
    }

    @MainActor static func render(_ img: NSImage, strokes: [AnnotationStroke]) -> NSImage? {
        let size = img.size
        let view = ZStack(alignment: .topLeading) {
            Image(nsImage: img).resizable().frame(width: size.width, height: size.height)
            AnnotationLayer(strokes: strokes, size: size)
        }
        .frame(width: size.width, height: size.height)
        let r = ImageRenderer(content: view)
        r.scale = 1
        return r.nsImage
    }
}

/// Dessin des traits (main levée, flèche, texte).
struct AnnotationLayer: View {
    let strokes: [AnnotationStroke]
    let size: CGSize

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { ctx, _ in
                let lw = max(2, min(size.width, size.height) / 160)
                for s in strokes where s.tool != .text {
                    let pts = s.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
                    guard let first = pts.first else { continue }
                    var path = Path()
                    path.move(to: first)
                    for q in pts.dropFirst() { path.addLine(to: q) }
                    if s.tool == .arrow, pts.count == 2 {
                        let a = atan2(pts[1].y - pts[0].y, pts[1].x - pts[0].x)
                        let head = lw * 5
                        for d in [CGFloat.pi * 0.83, -CGFloat.pi * 0.83] {
                            path.move(to: pts[1])
                            path.addLine(to: CGPoint(x: pts[1].x + head * cos(a + d), y: pts[1].y + head * sin(a + d)))
                        }
                    }
                    ctx.stroke(path, with: .color(s.color.color), style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round))
                }
            }
            ForEach(strokes.filter { $0.tool == .text }) { s in
                Text(s.text)
                    .font(.system(size: max(12, min(size.width, size.height) / 24), weight: .semibold))
                    .foregroundStyle(s.color.color)
                    .fixedSize()
                    .position(x: (s.points.first?.x ?? 0) * size.width, y: (s.points.first?.y ?? 0) * size.height)
                    .accessibilityLabel("Text label \(s.text)")
            }
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }
}

extension NSImage {
    var pngData: Data? {
        guard let tiff = tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}
#endif
