import AVFoundation
import FondationKit
import AVKit
import SwiftUI
import UIKit

// [ios-screens] Image dans l'image native (AVKit) pour l'aperçu navigateur et l'écran d'appareil.
// `BrowserPreviewRouteScreen.tsx` : bouton "Picture in picture" / "Exit picture in picture"
// (pip.enter / pip.exit), erreurs "Picture in picture is unavailable." et
// "The page has not shown yet. Try again in a moment." (PreviewStreamWebView.tsx).
// Les images viennent d'un fournisseur (instantané du WKWebView, capture de l'appareil) et sont
// poussées dans un AVSampleBufferDisplayLayer, source de l'AVPictureInPictureController.

@MainActor
@Observable
final class MobilePictureInPicture: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    private(set) var active = false
    var error: String?

    private let layer = AVSampleBufferDisplayLayer()
    private var host: UIView?
    private var controller: AVPictureInPictureController?
    private var timer: Timer?
    private var hasFrame = false
    /// Fournit l'image courante ; nil tant que rien n'est affiché.
    var frameProvider: (@MainActor (@escaping (UIImage?) -> Void) -> Void)?

    static var supported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    func toggle() {
        if active { controller?.stopPictureInPicture(); return }
        guard Self.supported else { NSLog("[pip] unsupported"); error = "Picture in picture is unavailable."; return }
        // Dictation wins (#19): switching the audio session to playback would stop the recording.
        if let reason = AudioSessionArbiter.shared.refusal(for: .pictureInPicture) { error = reason; return }
        // AVKit veut la catégorie playback active avant la création du contrôleur.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        prepare()
        pushFrame { [weak self] ok in
            guard let self else { return }
            guard ok else { self.error = "The page has not shown yet. Try again in a moment."; return }
            // Le contrôleur devient "possible" quand la couche a une image : attente bornée à 3 s.
            Task { @MainActor in
                for _ in 0..<30 {
                    if self.controller?.isPictureInPicturePossible == true { self.controller?.startPictureInPicture(); return }
                    self.pushFrame { _ in }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                NSLog("[pip] never possible, layer status %d, host in window %d", self.layer.status.rawValue, self.host?.window != nil ? 1 : 0)
                self.error = "Picture in picture is unavailable."
            }
        }
    }

    func stop() {
        controller?.stopPictureInPicture()
        timer?.invalidate(); timer = nil
    }

    private func prepare() {
        guard controller == nil else { return }
        layer.videoGravity = .resizeAspect
        // Couche d'origine visible mais minuscule : AVKit exige qu'elle soit dans la fenêtre.
        let v = UIView(frame: CGRect(x: 0, y: 0, width: 16, height: 9))
        v.alpha = 0.02
        v.isUserInteractionEnabled = false
        v.layer.addSublayer(layer)
        layer.frame = v.bounds
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.compactMap(\.keyWindow).first ?? scenes.flatMap(\.windows).first
        // Horloge de lecture : la couche affiche les images au temps hôte courant.
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase) == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
            layer.controlTimebase = timebase
        }
        window?.addSubview(v)
        host = v
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let c = AVPictureInPictureController(contentSource: source)
        c.delegate = self
        c.canStartPictureInPictureAutomaticallyFromInline = false
        controller = c
    }

    private func pushFrame(_ done: @escaping (Bool) -> Void) {
        guard let frameProvider else { done(false); return }
        frameProvider { [weak self] image in
            guard let self, let image, let buffer = Self.sampleBuffer(image) else { done(false); return }
            if self.layer.status == .failed { self.layer.flush() }
            self.layer.enqueue(buffer)
            self.hasFrame = true
            done(true)
        }
    }

    // MARK: Delegates

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in
            self.active = true
            self.timer?.invalidate()
            self.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.pushFrame { _ in } }
            }
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in
            self.active = false
            self.timer?.invalidate(); self.timer = nil
        }
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        NSLog("[pip] failed to start: %@", String(describing: error))
        Task { @MainActor in self.active = false; self.error = "Picture in picture is unavailable." }
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {}
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { false }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime) async {}

    // MARK: Image -> CMSampleBuffer

    nonisolated static func sampleBuffer(_ image: UIImage) -> CMSampleBuffer? {
        guard let cg = image.cgImage else { return nil }
        let w = cg.width, h = cg.height
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                     kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs, &pb) == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sb) == noErr, let sb else { return nil }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary], let first = arr.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return sb
    }
}

/// Bouton de barre (ControlPill pip.enter / pip.exit).
struct MobilePictureInPictureButton: View {
    let pip: MobilePictureInPicture

    var body: some View {
        Button { pip.toggle() } label: {
            Image(systemName: pip.active ? "pip.exit" : "pip.enter").font(.scaled(15)).foregroundStyle(MStyle.fg)
                .frame(width: 44, height: 44).mobileScreensGlass(Circle(), interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pip.active ? "Exit picture in picture" : "Picture in picture")
    }
}

// MARK: - Contrôle de l'onglet

struct MobileScreensPreviewControl: Decodable, Equatable {
    let controller: String
    let viewer: String?

    /// Identifiant stable de ce téléphone comme spectateur (gardé dans les préférences).
    static var me: String { PreviewViewerIdentity.id }

    /// previewStreamControlLabel.
    var label: String {
        switch controller {
        case "agent": return "Agent has control"
        case "viewer": return viewer == Self.me ? "You have control" : "Another viewer has control"
        default: return "Watching"
        }
    }
    var mine: Bool { controller == "viewer" && viewer == Self.me }
    var anotherViewer: Bool { controller == "viewer" && viewer != Self.me }

    static func fetch(_ base: URL, tab: String) async -> MobileScreensPreviewControl? {
        guard let (d, r) = try? await DaemonClient.shared.data(from: base.appendingPathComponent("api/preview/\(tab)/control")),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: d)
    }

    static func send(_ base: URL, tab: String, action: String) async -> MobileScreensPreviewControl? {
        var req = URLRequest(url: base.appendingPathComponent("api/preview/\(tab)/control"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["action": action, "viewer": me])
        guard let (d, r) = try? await DaemonClient.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: d)
    }
}

/// Barre de pilotage en verre posée en bas de la page (même barre que le flux du démon) :
/// "Agent is driving" / "You're driving", "Take control" ou "Give back to agent".
struct MobileScreensPreviewControlRow: View {
    let control: MobileScreensPreviewControl?
    let onTake: () -> Void
    let onGiveBack: () -> Void

    private var mode: PreviewDriveMode {
        guard let c = control else { return .connecting }
        if c.mine { return .you }
        if c.anotherViewer { return .otherViewer }
        return c.controller == "agent" ? .agent : .watching
    }

    var body: some View {
        PreviewDriveBar(mode: mode, onTake: onTake, onGiveBack: onGiveBack)
            .padding(.horizontal, 12).padding(.bottom, 10)
    }
}
