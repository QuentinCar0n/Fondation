import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// One Markdown image in a message: a box with the image's real proportions from the first
/// frame (size read from the host before any pixel), a soft shimmer while it loads, a fade-in,
/// a small ring for big files, and a compact tile with Retry when it cannot load. It never
/// stays on an endless "Loading image".
struct MarkdownImageTile: View {
    let source: MarkdownMediaSource
    let host: MarkdownMediaHost?
    let label: String
    let onLoaded: (MarkdownDecodedImage) -> Void
    let onTap: () -> Void

    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var meta: MarkdownMediaMeta?
    @State private var image: MarkdownDecodedImage?
    @State private var failure: MarkdownMediaError?
    @State private var attempt = 0
    @State private var opening = false

    static let maxWidth: CGFloat = 420
    static let maxHeight: CGFloat = 520
    /// Pixels asked of the host: enough for `maxWidth` on this screen, one bucket for every image.
    static var requestWidth: Int {
        #if os(iOS)
        MarkdownImageLoader.bucket(Int(maxWidth * 3))
        #else
        MarkdownImageLoader.bucket(Int(maxWidth * 2))
        #endif
    }

    init(source: MarkdownMediaSource, host: MarkdownMediaHost?, label: String,
         onLoaded: @escaping (MarkdownDecodedImage) -> Void, onTap: @escaping () -> Void) {
        self.source = source
        self.host = host
        self.label = label
        self.onLoaded = onLoaded
        self.onTap = onTap
        // A row rebuilt while scrolling shows its image at once, without a placeholder frame.
        _image = State(initialValue: MarkdownImageLoader.shared.cached(source, host: host, width: Self.requestWidth))
        known = MarkdownImageLoader.shared.knownPixelSize(source, host: host)
    }

    /// Pixel size learned earlier in this session (`MarkdownImageLoader.knownPixelSize`).
    private let known: CGSize?

    private var key: String { MarkdownImageLoader.imageKey(source, host: host, width: Self.requestWidth) }

    /// Width over height: the host's answer, else the decoded image, else 4:3.
    private var ratio: CGFloat {
        if let r = meta?.aspectRatio { return r }
        if let image, image.pixelSize.height > 0 { return image.pixelSize.width / image.pixelSize.height }
        if let known { return known.width / known.height }
        return 4 / 3
    }

    /// Points wide: the image's own size, never past `maxWidth` (a small icon stays small).
    private var width: CGFloat {
        let px = CGFloat(meta?.width ?? image.map { Int($0.pixelSize.width) } ?? known.map { Int($0.width) } ?? 0)
        let natural = px > 0 ? px / max(displayScale, 1) : Self.maxWidth
        return min(Self.maxWidth, max(natural, 48), Self.maxHeight * ratio)
    }

    var body: some View {
        Group {
            if let failure {
                errorTile(failure)
            } else {
                frame
            }
        }
        .task(id: "\(key)#\(attempt)") { await load() }
    }

    private var frame: some View {
        ZStack {
            if let image {
                Image(decorative: image.cgImage, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .transition(.opacity)
            } else {
                MarkdownImageShimmer()
                    .transition(.opacity)
                if let f = MarkdownMediaProgress.shared.fraction[key], (meta?.bytes ?? 0) > 1_500_000 {
                    MarkdownImageProgressRing(fraction: f)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .aspectRatio(ratio, contentMode: .fit)
        // Never wider than the image itself, `maxWidth`, or the column (a phone is narrower).
        .frame(maxWidth: width, alignment: .leading)
        // The corners and the border of the media cards (#29).
        .clipShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous).strokeBorder(DataSurface.hairline(scheme), lineWidth: 0.5))
        .contentShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
        .onTapGesture { if image != nil { onTap() } }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(image != nil ? [.isImage, .isButton] : [.isImage])
        .accessibilityLabel(image != nil ? label : "\(label), loading")
    }

    private func errorTile(_ e: MarkdownMediaError) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "photo")
                .glyphFont(17)
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.secondary.opacity(0.12)))
            VStack(alignment: .leading, spacing: 2) {
                Text(source.fileName).textFont(13, weight: .medium).lineLimit(1).truncationMode(.middle)
                Text(e.message).textFont(11).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 6)
            Button("Retry") { retry() }
                .textFont(12, weight: .medium)
                .fBorderedButton()
                .controlSize(.small)
            if case .host(let path) = source, let host, e.reason != "outside-workspace" {
                Button(opening ? "Opening…" : "Open on Mac") {
                    opening = true
                    Task {
                        _ = await MarkdownImageLoader.openOnHost(path, host: host)
                        opening = false
                    }
                }
                .textFont(12, weight: .medium)
                .fBorderedButton()
                .controlSize(.small)
                .disabled(opening)
            }
        }
        .padding(8)
        .frame(maxWidth: Self.maxWidth, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous).fill(Color.secondary.opacity(0.08)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(label), image unavailable. \(e.message)")
    }

    private func retry() {
        Task { await MarkdownImageLoader.shared.forget(source, host: host) }
        failure = nil
        attempt += 1
    }

    private func load() async {
        if let image {
            onLoaded(image)
            if meta == nil, known == nil { MarkdownImageLoader.shared.rememberPixelSize(image.pixelSize, source, host: host) }
            if meta == nil, !source.isHost { meta = try? await MarkdownImageLoader.shared.meta(source, host: host) }
            return
        }
        do {
            let m = try await MarkdownImageLoader.shared.meta(source, host: host)
            if let m { meta = m; MarkdownImageLoader.shared.rememberPixelSize(CGSize(width: m.width, height: m.height), source, host: host) }
            let img = try await MarkdownImageLoader.shared.image(source, host: host, width: Self.requestWidth, meta: m)
            if m == nil { MarkdownImageLoader.shared.rememberPixelSize(img.pixelSize, source, host: host) }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { image = img }
            onLoaded(img)
        } catch is CancellationError {
            // Scrolled away: the next appearance starts again (from the disk cache).
        } catch {
            if Task.isCancelled { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { failure = MarkdownMediaError.from(error) }
        }
    }
}

/// Soft moving highlight over a neutral box; a still box with Reduce Motion.
struct MarkdownImageShimmer: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.12))
            .overlay {
                if !reduceMotion {
                    ShimmerHighlight(Color.primary.opacity(0.07), width: 0.55, from: -0.55, to: 1, seconds: 1.4).clipped()
                }
            }
            .overlay {
                Image(systemName: "photo")
                    .glyphFont(20, weight: .regular)
                    .foregroundStyle(Color.secondary.opacity(0.45))
            }
    }
}

/// Download progress of a big image.
struct MarkdownImageProgressRing: View {
    let fraction: Double

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.15), lineWidth: 2.5)
            Circle().trim(from: 0, to: max(0.03, fraction))
                .stroke(Color.primary.opacity(0.6), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.15), value: fraction)
        }
        .frame(width: 22, height: 22)
        .padding(8)
        .background(.ultraThinMaterial, in: Circle())
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .padding(8)
        .accessibilityLabel("Downloading image")
        .accessibilityValue("\(Int(fraction * 100)) percent")
    }
}

#if os(iOS)
/// Full-screen viewer of a message's images: swipe between them, pinch or double tap to zoom,
/// drag to pan, Save and Share from the menu.
struct MarkdownImageViewer: View {
    let entries: [(alt: String, source: MarkdownMediaSource)]
    @State var index: Int
    let host: MarkdownMediaHost?
    /// The same pictures when an agent sent them (#29): they have the actions of their card.
    var files: [MediaFile] = []
    /// The picture on screen changed.
    var onPage: (Int) -> Void = { _ in }
    let onClose: () -> Void

    @State private var loaded: [Int: MarkdownDecodedImage] = [:]

    var body: some View {
        NavigationStack {
            TabView(selection: $index) {
                ForEach(entries.indices, id: \.self) { i in
                    MarkdownZoomablePage(source: entries[i].source, host: host, label: label(i)) { loaded[i] = $0 }
                        .tag(i)
                }
            }
            // No dots: the title says 2/2, and they covered the picture.
            .tabViewStyle(.page(indexDisplayMode: .never))
            .onChange(of: index) { onPage(index) }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { onClose() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier("fd.media.viewer.close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu { actions } label: { Image(systemName: "ellipsis") }
                        .accessibilityLabel("Media actions")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, onClose)
        .accessibilityIdentifier("fd.media.viewer")
    }

    private func label(_ i: Int) -> String {
        if files.indices.contains(i) { return files[i].spoken }
        return entries[i].alt.isEmpty ? entries[i].source.fileName : entries[i].alt
    }

    private var title: String {
        guard entries.indices.contains(index) else { return "Image" }
        let alt = entries[index].alt
        let base = alt.isEmpty ? entries[index].source.fileName : alt
        return entries.count > 1 ? "\(base)  \(index + 1)/\(entries.count)" : base
    }

    @ViewBuilder private var actions: some View {
        if files.indices.contains(index) {
            MediaMenuItems(files: [files[index]], anchor: MediaAnchor())
        } else if entries.indices.contains(index) {
            let entry = entries[index]
            let ui = loaded[index].map { UIImage(cgImage: $0.cgImage) }
            // A file name from the message can make an invalid URL: fall back to the index alone.
            let key = URL(string: "fondation-media://\(index)/\(entry.source.fileName)") ?? URL(string: "fondation-media://\(index)")!
            Button("Save image") { MediaBusy.shared.saveToLibrary(key, isVideo: false, image: ui) }
                .disabled(ui == nil)
            Button("Share") { MediaBusy.shared.share(key, data: loaded[index]?.data ?? ui?.pngData(), name: entry.source.fileName) }
                .disabled(ui == nil)
            switch entry.source {
            case .host(let path):
                Button("Copy full path") { UIPasteboard.general.string = path }
                if let host {
                    Button("Open on Mac") { Task { _ = await MarkdownImageLoader.openOnHost(path, host: host) } }
                }
            case .local(let u):
                Button("Copy full path") { UIPasteboard.general.string = u.path }
            case .web(let u):
                Button("Copy URL") { UIPasteboard.general.string = u.absoluteString }
            case .media:
                EmptyView()
            }
        }
    }
}

/// One page of the viewer: the full image, zoomable.
struct MarkdownZoomablePage: View {
    let source: MarkdownMediaSource
    let host: MarkdownMediaHost?
    let label: String
    let onLoaded: (MarkdownDecodedImage) -> Void

    @State private var image: MarkdownDecodedImage?
    @State private var preview: MarkdownDecodedImage?
    @State private var failure: MarkdownMediaError?
    @State private var tries = 0
    @State private var scale: CGFloat = 1
    @State private var base: CGFloat = 1

    init(source: MarkdownMediaSource, host: MarkdownMediaHost?, label: String = "", onLoaded: @escaping (MarkdownDecodedImage) -> Void) {
        (self.source, self.host, self.label, self.onLoaded) = (source, host, label, onLoaded)
        // The picture of the thumbnail is there in the first frame: it is the one that flies (#25).
        _preview = State(initialValue: MarkdownImageLoader.shared.largestCached(source, host: host))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let shown = image ?? preview {
                    ScrollView([.horizontal, .vertical], showsIndicators: false) {
                        Image(decorative: shown.cgImage, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: geo.size.width * scale, height: geo.size.height * scale)
                            .imageZoomPicture(UIImage(cgImage: shown.cgImage))
                            .accessibilityElement()
                            .accessibilityAddTraits(.isImage)
                            .accessibilityLabel(label)
                            .accessibilityZoomAction { setScale($0.direction == .zoomIn ? min(scale * 2, 8) : max(scale / 2, 1)) }
                    }
                    .scrollDisabled(scale <= 1)
                    .onTapGesture(count: 2) { withAnimation(.easeOut(duration: 0.2)) { setScale(scale > 1 ? 1 : 2.5) } }
                    .simultaneousGesture(MagnifyGesture()
                        .onChanged { v in scale = max(1, min(base * v.magnification, 8)) }
                        .onEnded { _ in base = scale })
                    if image == nil, failure == nil { ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(.bottom, 40) }
                } else if let failure {
                    MediaNote(text: failure.message, what: label, onBlack: true, retry: failure.isFinal ? nil : { tries += 1 })
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task(id: "\(source)#\(tries)") { await load() }
    }

    private func setScale(_ s: CGFloat) {
        scale = s
        base = s
    }

    private func load() async {
        failure = nil
        // The thumbnail already on screen shows at once; the full image replaces it.
        preview = MarkdownImageLoader.shared.largestCached(source, host: host)
        if let p = preview { onLoaded(p) }
        do {
            let meta = try await MarkdownImageLoader.shared.meta(source, host: host)
            let full = try await MarkdownImageLoader.shared.image(source, host: host, width: nil, meta: meta)
            image = full
            onLoaded(full)
        } catch is CancellationError {
        } catch {
            // Behind a thumbnail it only stops the wait: the picture is there, less sharp.
            if !Task.isCancelled { failure = MarkdownMediaError.from(error) }
        }
    }
}
#endif
