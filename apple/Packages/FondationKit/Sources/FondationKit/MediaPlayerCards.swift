import AVFoundation
import SwiftUI

// The cards of a video and of a sound (#29). Both start on a tap, wait without moving anything, and say
// what went wrong in the place of the media.

/// The round button of both: play, pause, and a wait that lasts. A tap during the wait gives it up.
private struct MediaPlayButton: View {
    let playing: Bool
    let waiting: Bool
    let size: CGFloat
    let glyph: CGFloat
    let ground: Color
    let ink: Color
    /// Of the wait sign, over `ground`.
    let sign: ColorScheme
    let action: () -> Void

    var body: some View {
        MediaWait(waiting: waiting) { waiting in
            Button(action: action) {
                Circle().fill(ground)
                    .frame(width: size, height: size)
                    .overlay {
                        if waiting {
                            ProgressView().controlSize(.small).tint(ink).environment(\.colorScheme, sign)
                        } else {
                            Image(systemName: playing ? "pause.fill" : "play.fill").glyphFont(glyph).foregroundStyle(ink)
                        }
                    }
                    .contentShape(Circle())
            }
            .buttonStyle(MediaPlayStyle())
        }
    }
}

private struct MediaPlayStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !FMotion.reduced ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(FMotion.fade, value: configuration.isPressed)
    }
}

// MARK: - Video

/// A still picture and a play button. The video plays in its place, with the controls of the system
/// and their full screen.
struct MediaVideoCard: View {
    let file: MediaFile
    let id: String
    @State private var reading = false
    @State private var noPoster: MarkdownMediaError?

    var body: some View {
        let stage = MediaVideoStage.shared, session = stage.session(id)
        // While it plays, its own controls say where it is.
        let at = session == nil ? stage.position(of: file) : 0
        MediaCardShell(title: file.title, files: [file], onTranscript: file.hash == nil ? nil : { reading = true }, onFullScreen: fullScreen,
                       widest: MediaTime.detail(at: file.seconds, of: file.seconds)) {
            Text(MediaTime.detail(at: at, of: file.seconds) ?? "")
        } content: {
            MediaSingleFrame(aspect: file.aspect) {
                Color.black
                ZStack {
                    if let session { MediaVideoSurface(session: session).id(ObjectIdentifier(session)) }
                    if session?.ready != true { cover(session).transition(.opacity) }
                }
                .animation(FMotion.fade, value: session?.ready)
            }
            // Under the reason there is nothing left to use.
            .accessibilityHidden(session?.failure != nil)
            .overlay {
                if let why = session?.failure {
                    MediaNote(text: why.message, what: file.spoken, onBlack: true, retry: why.isFinal ? nil : { stage.play(file, card: id) })
                        .background(Color.black)
                }
            }
        }
        .modifier(MediaTranscriptPresenter(file: file, reading: $reading) { at in
            reading = false
            stage.play(file, card: id, at: at)
        })
    }

    /// On the iPhone and iPad the player always has its own button.
    private var fullScreen: (() -> Void)? {
        #if os(macOS)
        { Task { await MediaVideoStage.shared.playFullScreen(file, card: id) } }
        #else
        nil
        #endif
    }

    private func cover(_ session: MediaVideoSession?) -> some View {
        // Paused before its first picture came, by a dictation for example: the next tap plays it.
        let waiting = session?.active == true
        return ZStack {
            Color.black
            if let poster = file.poster {
                // Without its picture the card stays black, and the video plays.
                MediaPicture(file: file, source: .media(poster), bytes: poster.size, pixels: MediaPicture.pixels([file], 0), problem: $noPoster)
            } else if case .url(let url) = file.place {
                MediaFirstFrame(url: url)
            }
            MediaPlayButton(playing: false, waiting: waiting, size: MediaCardMetrics.playSize, glyph: 22,
                            ground: .black.opacity(0.6), ink: .white, sign: .dark) {
                if waiting { MediaVideoStage.shared.stop() } else { MediaVideoStage.shared.play(file, card: id) }
            }
            .accessibilityLabel(waiting ? "Stop loading \(file.spoken)" : "Play \(file.spoken)")
            .accessibilityValue(file.seconds > 0 ? "Video, \(MediaTime.spoken(file.seconds))" : "Video")
            .accessibilityAddTraits(.startsMediaSession)
            .accessibilityIdentifier("fd.media.video.play")
        }
    }
}

/// The first picture of a video cited in a message: nobody sent a still one for it.
private struct MediaFirstFrame: View {
    let url: URL
    @State private var image: CGImage?

    var body: some View {
        Color.clear
            .overlay { if let image { Image(decorative: image, scale: 1).resizable().scaledToFit().transition(.opacity) } }
            .animation(FMotion.fade, value: image == nil)
            .task(id: url) {
                let maker = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                maker.appliesPreferredTrackTransform = true
                maker.maximumSize = CGSize(width: 1_280, height: 1_280)
                image = try? await maker.image(at: .zero).image
            }
    }
}

// MARK: - Sound

struct MediaAudioCard: View {
    let file: MediaFile
    let id: String
    /// Seconds under the finger. The sound jumps there when the finger leaves.
    @State private var scrub: Double?
    @State private var reading = false

    var body: some View {
        MediaCardShell(title: file.title, files: [file], onTranscript: file.hash == nil ? nil : { reading = true },
                       widest: Self.widest(file, MediaAudioPlayer.shared.duration(of: file))) {
            MediaAudioTime(file: file, scrub: scrub)
        } content: {
            HStack(spacing: 12) {
                MediaAudioButton(file: file)
                MediaAudioTrack(file: file, scrub: $scrub)
            }
            .padding(.horizontal, MediaCardMetrics.padding)
            .padding(.vertical, 12)
        }
        .modifier(MediaTranscriptPresenter(file: file, reading: $reading) { MediaAudioPlayer.shared.play(file, at: $0) })
    }

    /// A sound cited in a message has no length before it is opened: the room of its time is there already.
    static func widest(_ file: MediaFile, _ length: Double) -> String? {
        let text = MediaTime.detail(at: length, of: length), usual = "00:00 of 00:00"
        return file.seconds > 0 || (text?.count ?? 0) > usual.count ? text : usual
    }
}

private struct MediaAudioButton: View {
    let file: MediaFile
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let phase = MediaAudioPlayer.shared.phase(of: file)
        let on = phase == .playing || phase == .loading
        MediaPlayButton(playing: on, waiting: phase == .loading, size: 44, glyph: 17,
                        ground: DataSurface.primary(scheme), ink: DataSurface.card(scheme), sign: scheme == .dark ? .light : .dark) {
            MediaAudioPlayer.shared.toggle(file)
        }
        .accessibilityLabel("\(on ? "Pause" : "Play") \(file.spoken)")
        .accessibilityValue(phase == .loading ? "Loading" : "Audio")
        .accessibilityAddTraits(.startsMediaSession)
        .accessibilityIdentifier("fd.media.audio.play")
    }
}

/// "0:31 of 1:32". Alone, so a sound that plays only draws this and its bars again.
private struct MediaAudioTime: View {
    let file: MediaFile
    let scrub: Double?

    var body: some View {
        let player = MediaAudioPlayer.shared
        Text(MediaTime.detail(at: scrub ?? player.position(of: file), of: player.duration(of: file)) ?? "")
    }
}

private struct MediaAudioTrack: View {
    let file: MediaFile
    @Binding var scrub: Double?
    @TextSize private var height: CGFloat = 44
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let player = MediaAudioPlayer.shared
        Group {
            if case .failed(let why) = player.phase(of: file) {
                HStack(spacing: 8) {
                    Text(why.message).textFont(15).lineLimit(2).minimumScaleFactor(0.6)
                        .foregroundStyle(FStyle.hex(ArtifactTokens.secondaryHex(scheme)))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    // The play button next to it does the same: very large text needs the room.
                    if !why.isFinal, !typeSize.isAccessibilitySize { MediaRetryButton(what: file.spoken) { player.play(file) } }
                }
            } else {
                let length = player.duration(of: file), at = scrub ?? player.position(of: file), step = max(5, length / 20)
                MediaWaveform(levels: file.waveform, part: length > 0 ? min(at / length, 1) : 0)
                    .modifier(MediaScrub(length: length, scrub: $scrub) { player.seek(file, to: $0) })
                    .accessibilityElement()
                    .accessibilityLabel("Position in \(file.spoken)")
                    .accessibilityValue(MediaTime.detail(at: at, of: length, MediaTime.spoken) ?? "")
                    .accessibilityAdjustableAction { player.seek(file, to: $0 == .increment ? at + step : at - step) }
                    .accessibilityIdentifier("fd.media.audio.position")
                    #if os(macOS)
                    // Reached with Tab when the keyboard moves through the controls. A click leaves the
                    // keyboard where it is.
                    .focusable(length > 0, interactions: .activate)
                    .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                        player.seek(file, to: press.key == .rightArrow ? at + step : at - step)
                        return .handled
                    }
                    #endif
            }
        }
        // The same height in every state, with room for the reason in the size of text of the person.
        .frame(height: min(height, 96))
    }
}

/// The loudness of the sound from start to end, darker up to where it is. Without levels, a plain line.
/// Time goes from left to right in every language.
struct MediaWaveform: View {
    let levels: [Int]
    /// Heard already, 0 to 1.
    let part: Double
    @Environment(\.colorScheme) private var scheme

    private static let bar: CGFloat = 3
    private static let gap: CGFloat = 3

    var body: some View {
        let rest = DataHue.graphite.mark(scheme), heard = DataSurface.primary(scheme)
        Canvas { canvas, size in
            let shape = Self.shape(levels, size)
            canvas.fill(shape, with: .color(rest))
            canvas.clip(to: Path(CGRect(x: 0, y: 0, width: size.width * part, height: size.height)))
            canvas.fill(shape, with: .color(heard))
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    static func shape(_ levels: [Int], _ size: CGSize) -> Path {
        var path = Path()
        let round = CGSize(width: bar / 2, height: bar / 2)
        guard !levels.isEmpty else {
            path.addRoundedRect(in: CGRect(x: 0, y: (size.height - bar) / 2, width: size.width, height: bar), cornerSize: round)
            return path
        }
        let count = max(1, Int((size.width + gap) / (bar + gap)))
        let step = count > 1 ? (size.width - bar) / CGFloat(count - 1) : 0
        for (i, level) in MediaWave.bars(levels, count: count).enumerated() {
            let height = max(bar, size.height * level)
            path.addRoundedRect(in: CGRect(x: CGFloat(i) * step, y: (size.height - height) / 2, width: bar, height: height), cornerSize: round)
        }
        return path
    }
}

// MARK: - Moving in the sound

/// A tap or a sideways drag moves in the sound. Up and down stay with the conversation.
private struct MediaScrub: ViewModifier {
    let length: Double
    @Binding var scrub: Double?
    let seek: (Double) -> Void
    @State private var width: CGFloat = 1

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max($0, 1) }
            .onTapGesture(coordinateSpace: .local) { seek(seconds($0.x)) }
            #if os(iOS)
            .gesture(MediaPan(moved: { scrub = seconds($0) }, ended: end))
            #else
            .gesture(DragGesture(minimumDistance: 3).onChanged { scrub = seconds($0.location.x) }.onEnded { end($0.location.x) })
            #endif
            .allowsHitTesting(length > 0)
    }

    private func seconds(_ x: CGFloat) -> Double { Double(min(max(x / width, 0), 1)) * length }

    /// Nil: the system took the finger, for a call or a gesture of its own.
    private func end(_ x: CGFloat?) {
        if let x { seek(seconds(x)) }
        scrub = nil
    }
}

#if os(iOS)
private struct MediaPan: UIGestureRecognizerRepresentable {
    let moved: (CGFloat) -> Void
    let ended: (CGFloat?) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        switch pan.state {
        case .began, .changed: moved(context.converter.localLocation.x)
        case .ended: ended(context.converter.localLocation.x)
        case .cancelled, .failed: ended(nil)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let speed = pan.velocity(in: pan.view)
            return abs(speed.x) > abs(speed.y)
        }

        /// The swipe between chats and the swipe that goes back wait until this one gives up.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer
        }
    }
}
#endif

extension MediaFile {
    /// Nil for a file that no daemon keeps.
    var hash: String? { if case .daemon(let ref) = place { ref.hash } else { nil } }
}
