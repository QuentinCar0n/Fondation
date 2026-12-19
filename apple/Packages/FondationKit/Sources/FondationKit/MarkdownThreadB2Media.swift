#if os(iOS)
import AVFoundation
import SwiftUI
import UIKit

// [threads-B2] Médias non image d'une réponse (T3 ThreadFeed.tsx 4040-4075, ThreadInlineFilePreview.tsx) :
// - audio : carte « Open <nom> » (icône, nom, « Audio · <taille> » ou « Audio », chevron) puis lecteur en ligne :
//   bouton « Play audio » / « Pause audio » / « Retry audio », barre de progression et
//   « m:ss / m:ss », « Loading… » ou « Unavailable · tap play to retry » ;
// - document ou fichier (pdf, docx, zip…) : lien texte au nom du fichier, libellé d'accessibilité
//   « Open <nom> » (« Open file » sans nom), qui ouvre le fichier.

enum MarkdownB2MediaKind {
    case audio, file

    static func of(_ url: URL) -> MarkdownB2MediaKind? {
        let ext = url.pathExtension.lowercased()
        if ["mp3", "m4a", "wav", "aac", "aif", "aiff", "caf", "flac", "ogg", "opus"].contains(ext) { return .audio }
        if ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers", "zip", "gz", "tar",
            "txt", "rtf", "csv", "json", "md", "log", "html", "xml", "yaml", "yml"].contains(ext) { return .file }
        return nil
    }
}

/// Lien texte d'un document (T3 `<Text accessibilityRole="link" accessibilityLabel="Open <name>">`).
struct MarkdownFileMediaLink: View {
    let url: URL
    let alt: String
    @Environment(\.openURL) private var openURL

    private var name: String {
        let n = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        return n.isEmpty || n == "/" ? (alt.isEmpty ? "Open file" : alt) : n
    }

    var body: some View {
        Button { openURL(url) } label: {
            Text(name).font(.system(size: 15)).foregroundStyle(FondationPalette.workingBlue)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isLink)
        .accessibilityRemoveTraits(.isButton)
        .accessibilityLabel("Open \(name)")
    }
}

@MainActor
@Observable
final class MarkdownAudioModel {
    var player: AVPlayer?
    var playing = false
    var busy = false
    var error = false
    var current: Double = 0
    var duration: Double = 0
    var loaded = false
    private var timeObserver: Any?
    private var statusTask: Task<Void, Never>?

    func toggle(_ url: URL) {
        if playing { player?.pause(); playing = false; return }
        if error || player == nil { start(url); return }
        player?.play(); playing = true
    }

    private func start(_ url: URL) {
        stop()
        error = false
        busy = true
        let p = AVPlayer(url: url)
        player = p
        timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.current = t.seconds
                if let d = p.currentItem?.duration.seconds, d.isFinite { self.duration = d }
                if let d = p.currentItem?.duration.seconds, d.isFinite, t.seconds >= d - 0.05, self.playing {
                    self.playing = false
                    p.seek(to: .zero)
                }
            }
        }
        statusTask = Task { [weak self] in
            for _ in 0..<200 {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, let item = p.currentItem else { return }
                switch item.status {
                case .readyToPlay:
                    self.busy = false; self.loaded = true
                    if item.duration.seconds.isFinite { self.duration = item.duration.seconds }
                    p.play(); self.playing = true
                    return
                case .failed:
                    self.busy = false; self.error = true; self.playing = false
                    return
                default: continue
                }
            }
            self?.busy = false; self?.error = true
        }
    }

    func stop() {
        statusTask?.cancel()
        if let o = timeObserver { player?.removeTimeObserver(o) }
        timeObserver = nil
        player?.pause()
        player = nil
        playing = false
    }
}

/// Lecteur audio en ligne (T3 ThreadInlineFilePreview InlineAudio + FileCardHeader).
struct MarkdownAudioPreview: View {
    let url: URL
    let alt: String
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var scheme
    @State private var model = MarkdownAudioModel()
    @State private var size: Int64?

    private var name: String {
        let n = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        return n.isEmpty ? (alt.isEmpty ? "Audio" : alt) : n
    }

    private static func stamp(_ s: Double) -> String {
        let v = s.isFinite ? max(0, Int(s)) : 0
        return "\(v / 60):" + String(format: "%02d", v % 60)
    }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                model.stop()
                openURL(url)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "waveform").font(.system(size: 18)).foregroundStyle(.secondary)
                        .frame(width: 40, height: 48)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name).font(.system(size: 14, weight: .medium)).foregroundStyle(.primary).lineLimit(1)
                        Text(size.map { "Audio · \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))" } ?? "Audio")
                            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(height: 72)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(name)")
            HStack(spacing: 12) {
                Button { model.toggle(url) } label: {
                    Image(systemName: model.playing ? "pause.fill" : "play.fill").font(.system(size: 18))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.playing ? "Pause audio" : model.error ? "Retry audio" : "Play audio")
                VStack(alignment: .leading, spacing: 8) {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule().fill(Color.secondary)
                                .frame(width: model.duration > 0 ? g.size.width * min(1, model.current / model.duration) : 0)
                        }
                    }
                    .frame(height: 4)
                    .accessibilityElement()
                    .accessibilityLabel("Progress")
                    .accessibilityValue("\(Int(model.current)) of \(Int(model.duration))")
                    Text(model.error ? "Unavailable · tap play to retry"
                         : model.busy ? "Loading…"
                         : "\(Self.stamp(model.current)) / \(model.loaded ? Self.stamp(model.duration) : "--:--")")
                        .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
            .frame(height: 56)
        }
        .frame(maxWidth: MarkdownImageBlock.maxWidth)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.1)))
        .task(id: url) { size = await Self.size(of: url) }
        .onDisappear { model.stop() }
    }

    private static func size(of url: URL) async -> Int64? {
        if url.isFileURL {
            return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        guard let (_, r) = try? await DaemonClient.shared.data(for: req), let h = r as? HTTPURLResponse,
              h.statusCode == 200, h.expectedContentLength > 0 else { return nil }
        return h.expectedContentLength
    }
}
#endif
