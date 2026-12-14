#if os(iOS)
import AVKit
import SwiftUI
import UIKit

/// Vidéo Markdown d'un message (T3 iOS `ThreadMarkdownVideo` / `MediaVideoPlayer`) : vignette 16:9 arrondie
/// avec bouton lecture, appui = lecteur plein écran, appui long = actions média (Copy URL, Save video, Share).
/// La vignette est extraite hors du fil principal (AVAssetImageGenerator).
struct MarkdownVideoPreview<Actions: View>: View {
    let url: URL
    let label: String
    @ViewBuilder let actions: () -> Actions
    @Environment(\.timelineCanReadHostFiles) private var canReadHostFiles
    @State private var poster: UIImage?
    @State private var failed = false
    @State private var playing = false
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            preview
            // MediaVideoPlayer.tsx VideoActionBar : bouton Save / Saving… / Saved, puis menu "Media actions".
            HStack(spacing: 0) {
                MediaVideoSaveButton(url: url)
                Menu { actions() } label: {
                    Image(systemName: "ellipsis").font(.system(size: 16)).foregroundStyle(.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Media actions")
            }
        }
    }

    private var preview: some View {
        Button { if !failed && !denied { playing = true } } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.12))
                if let poster {
                    Image(uiImage: poster).resizable().scaledToFill()
                }
                if failed {
                    Color.black
                } else if poster == nil {
                    // MediaVideoPlayer.tsx : indicateur "Loading video" tant que la vidéo charge.
                    ProgressView().tint(.white)
                        .accessibilityLabel("Loading video")
                } else {
                    Image(systemName: "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .background(.black.opacity(0.55), in: Circle())
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxWidth: MarkdownImageBlock.maxWidth)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(denied ? "\(label). \(Self.deniedText)" : failed ? "\(label). Video unavailable" : "Play \(label)")
        .accessibilityValue(poster == nil && !failed ? "Loading video" : "")
        .accessibilityAddTraits(.startsMediaSession)
        .accessibilityHint("Touch and hold for media actions")
        .contextMenu { actions() }
        .task(id: "\(url.absoluteString)#\(attempt)") { await loadPoster() }
        .fullScreenCover(isPresented: $playing) {
            MarkdownVideoPlayerScreen(url: url) { playing = false }
        }
        .overlay {
            if denied {
                // [threads-B2] T3 ThreadMarkdownVideo.tsx 52-56 : fichier de la machine sans portée filesystem:read.
                Text(Self.deniedText).font(.system(size: 13)).foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center).padding(.horizontal, 16)
            } else if failed {
                // MediaVideoPlayer.tsx 115-130 : "Video unavailable" + Retry (libellé "Retry video").
                VStack(spacing: 4) {
                    Text("Video unavailable").font(.system(size: 13)).foregroundStyle(.white.opacity(0.8))
                    Button("Retry") { failed = false; attempt += 1 }
                        .font(.system(size: 13)).foregroundStyle(.white)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("Retry video")
                }
            }
        }
    }

    /// [threads-B2] Vidéo de la machine (chemin de fichier) que la connexion ne peut pas lire.
    private var denied: Bool { url.isFileURL && !canReadHostFiles }
    static var deniedText: String {
        "Video unavailable. This connection cannot read host files. Pair again with a new link to view it."
    }

    private func loadPoster() async {
        if denied { failed = true; return }
        let ms = UserDefaults.standard.integer(forKey: "FONDATION_MEDIA_DELAY_MS")
        if ms > 0 { try? await Task.sleep(for: .milliseconds(ms)) }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 840, height: 840)
        do {
            let (cg, _) = try await gen.image(at: .zero)
            poster = UIImage(cgImage: cg)
        } catch {
            failed = true
        }
    }
}

private struct MarkdownVideoPlayerScreen: View {
    let url: URL
    let onClose: () -> Void
    @State private var player: AVPlayer?
    @State private var ready = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let player { VideoPlayer(player: player).ignoresSafeArea() }
            if !ready {
                ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Loading video").allowsHitTesting(false)
            }
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 44, height: 44).background(.black.opacity(0.5), in: Circle())
            }
            .padding(16)
            .accessibilityLabel("Close")
        }
        .onAppear {
            let p = AVPlayer(url: url)
            player = p
            p.play()
        }
        .task {
            // Prête dès que la première image est décodée (status readyToPlay de l'élément).
            while !ready {
                if player?.currentItem?.status == .readyToPlay { ready = true; break }
                if player?.currentItem?.status == .failed { break }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        .onDisappear { player?.pause() }
    }
}
#endif
