import AVFoundation
import CoreMedia
import Foundation
import QuartzCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Flux vidéo H.264 d'un simulateur (`/api/devices/{id}/stream`, WebSocket) : le démon encode le
// framebuffer du simulateur avec VideoToolbox, l'app décode avec AVSampleBufferDisplayLayer
// (affichage immédiat, aucune file). Les touches partent sur le même socket, en direct
// (down, move, up), vers le port HID du simulateur. Sans flux (démon ancien, Android, erreur),
// l'écran repasse aux frames JPEG.
//
// Les images ne passent jamais par le thread principal : chaque message binaire est mis en
// CMSampleBuffer et donné au renderer dans le rappel de réception (file de URLSession), puis la
// réception suivante part aussitôt. Le thread principal ne voit que les changements d'état
// (premier rendu, taille, débit affiché deux fois par seconde) : un SwiftUI occupé ne retarde
// plus la vidéo, et la vidéo ne réévalue plus les vues à chaque image.

@MainActor
@Observable
public final class DeviceVideoStream {
    public enum State: Equatable {
        case connecting
        case live
        case unavailable(String?)
    }

    /// Place de l'écran à l'affichage. Le mur « Live devices » montre tous les appareils en
    /// petites vignettes à faible cadence ; l'appareil ouvert garde la pleine cadence. Le démon
    /// encode au niveau du spectateur le plus exigeant, une vignette ne dégrade jamais la vue
    /// ouverte. Les vignettes (`tile=1`) partagent le budget du mur selon la règle de Jumpspace
    /// (`DirtyWeights`) : l'appareil qui bouge reçoit le débit, un appareil immobile garde un
    /// plancher.
    public enum Profile: String, Sendable, CaseIterable {
        /// Appareil ouvert, interactif.
        case focus
        /// Vignette du mur.
        case tile
        /// Mini aperçu de la barre de saut rapide.
        case peek
    }

    public private(set) var state: State = .connecting
    /// Taille de la vidéo en pixels (orientation du framebuffer).
    public private(set) var videoSize: CGSize?
    /// Images affichées par seconde (mise à jour deux fois par seconde).
    public private(set) var fps: Double = 0
    /// Aller-retour ping/pong du socket, en ms.
    public private(set) var rttMs: Int?
    /// Le démon envoie les touches directement au simulateur (sinon : entrée HTTP classique).
    public private(set) var directTouch = false

    @ObservationIgnored public let layer: AVSampleBufferDisplayLayer
    @ObservationIgnored private let pipe: DeviceVideoPipe
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let url: URL
    @ObservationIgnored private var task: URLSessionWebSocketTask?
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var lowered = false
    @ObservationIgnored private let relay: Bool
    @ObservationIgnored public private(set) var profile: Profile

    /// `relay` : hôte joint par le relais (bande passante plus faible), sinon réseau local.
    public init(session: URLSession, base: URL, deviceId: String, relay: Bool, profile: Profile = .focus) {
        self.session = session
        self.relay = relay
        self.profile = profile
        var c = URLComponents(url: base.appendingPathComponent("api/devices/\(deviceId)/stream"),
                              resolvingAgainstBaseURL: false)!
        c.scheme = base.scheme == "https" ? "wss" : "ws"
        let p = Self.params(relay: relay, profile: profile)
        c.queryItems = [
            .init(name: "fps", value: String(p.fps)),
            .init(name: "bitrate", value: String(p.bitrate)),
            .init(name: "scale", value: String(p.scale)),
            .init(name: "tile", value: profile == .focus ? "0" : "1"),
        ]
        url = c.url!
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.preventsDisplaySleepDuringVideoPlayback = false
        self.layer = layer
        pipe = DeviceVideoPipe(layer: layer)
    }

    /// Débit visé (pur, testé) : 60 i/s et pleine définition en local, 30 i/s et demi-taille via le relais.
    public nonisolated static func params(relay: Bool) -> (fps: Int, bitrate: Int, scale: Double) {
        params(relay: relay, profile: .focus)
    }

    /// Débit par place (pur, testé). Vignette : 15 i/s en local, 8 via le relais, à peine plus
    /// grande que son affichage ; aperçu : 5 i/s, taille minimale.
    public nonisolated static func params(relay: Bool, profile: Profile) -> (fps: Int, bitrate: Int, scale: Double) {
        switch (profile, relay) {
        case (.focus, false): (60, 8_000_000, 0.75)
        case (.focus, true): (30, 1_500_000, 0.5)
        case (.tile, false): (15, 1_200_000, 0.35)
        case (.tile, true): (8, 400_000, 0.25)
        case (.peek, false): (5, 400_000, 0.25)
        case (.peek, true): (5, 400_000, 0.25)
        }
    }

    /// Change la place de l'écran sans rouvrir le socket (le démon recalcule l'encodage).
    public func setProfile(_ p: Profile) {
        guard p != profile else { return }
        profile = p
        lowered = false
        let v = Self.params(relay: relay, profile: p)
        send(["type": "rate", "fps": v.fps, "bitrate": v.bitrate, "scale": v.scale, "tile": p != .focus])
    }

    public func start() {
        stopped = false
        connect()
    }

    public func stop() {
        stopped = true
        pingTask?.cancel()
        watchdog?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }

    /// Touche en direct, coordonnées en fractions de la vidéo.
    public func touch(_ phase: String, x: Double, y: Double) {
        send(["type": "touch", "phase": phase, "x": x, "y": y])
    }

    public func requestKeyframe() { send(["type": "keyframe"]) }

    private func send(_ o: [String: Any]) {
        guard let task, let d = try? JSONSerialization.data(withJSONObject: o),
              let s = String(data: d, encoding: .utf8) else { return }
        task.send(.string(s)) { _ in }
    }

    private func connect() {
        guard !stopped else { return }
        let t = DaemonClient.shared.webSocketTask(with: url, via: session)
        t.maximumMessageSize = 8 << 20
        task = t
        state = .connecting
        pipe.reset()
        t.resume()
        Self.pump(t, pipe: pipe, owner: DeviceVideoOwner(self))
        pingTask?.cancel()
        pingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.send(["type": "ping", "t": CACurrentMediaTime()])
                try? await Task.sleep(for: .seconds(2))
            }
        }
        // Aucune image en 6 s : on rend la main au flux JPEG.
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, !Task.isCancelled, self.state == .connecting else { return }
            self.fail("No video from the host.")
        }
    }

    private func fail(_ reason: String?) {
        state = .unavailable(reason)
        stop()
    }

    /// Réception en chaîne hors du thread principal : l'image va au renderer ici même.
    private nonisolated static func pump(_ t: URLSessionWebSocketTask, pipe: DeviceVideoPipe, owner: DeviceVideoOwner) {
        t.receive { result in
            switch result {
            case .success(.data(let d)):
                let events = pipe.ingest(d)
                if !events.isEmpty {
                    Task { @MainActor in owner.stream?.apply(events, from: t) }
                }
                pump(t, pipe: pipe, owner: owner)
            case .success(.string(let s)):
                Task { @MainActor in owner.stream?.handleText(s, from: t) }
                pump(t, pipe: pipe, owner: owner)
            case .success:
                pump(t, pipe: pipe, owner: owner)
            case .failure:
                Task { @MainActor in owner.stream?.receiveFailed(t) }
            }
        }
    }

    private func receiveFailed(_ t: URLSessionWebSocketTask) {
        guard task === t else { return }
        if state == .live, !stopped {
            // Coupure en cours de route : une reconnexion, puis repli JPEG si elle échoue.
            connect()
        } else {
            fail(nil)
        }
    }

    private func apply(_ events: [DeviceVideoPipe.Event], from t: URLSessionWebSocketTask) {
        guard task === t else { return }
        for e in events {
            switch e {
            case .size(let s): if videoSize != s { videoSize = s }
            case .rendered:
                if state != .live { state = .live; watchdog?.cancel() }
            case .fps(let f): if fps != f { fps = f }
            case .needKeyframe: requestKeyframe()
            }
        }
    }

    private func handleText(_ s: String, from t: URLSessionWebSocketTask) {
        guard task === t,
              let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { return }
        switch o["type"] as? String {
        case "hello": directTouch = (o["hid"] as? Bool) ?? false
        case "pong":
            if let t = o["t"] as? Double {
                let rtt = Int((CACurrentMediaTime() - t) * 1000)
                rttMs = rtt
                adapt(rtt: rtt)
            }
        case "unavailable": fail(o["reason"] as? String)
        default: break
        }
    }

    /// Lien lent (aller-retour > 250 ms) : 20 i/s et débit réduit, une seule fois par session.
    private func adapt(rtt: Int) {
        guard rtt > 250, !lowered else { return }
        lowered = true
        let p = Self.params(relay: relay, profile: profile)
        guard p.fps > 20 else { return }
        send(["type": "rate", "fps": 20, "bitrate": min(p.bitrate, 900_000), "scale": p.scale])
    }

    /// Paquet « format » (pur, testé) : u16 largeur, u16 hauteur, u8 nombre, puis (u16 taille, SPS/PPS).
    public nonisolated static func parseFormat(_ d: Data) -> (width: Int, height: Int, sets: [Data])? {
        let b = [UInt8](d)
        guard b.count >= 5 else { return nil }
        let w = Int(b[0]) << 8 | Int(b[1]), h = Int(b[2]) << 8 | Int(b[3])
        var i = 5
        var sets: [Data] = []
        for _ in 0..<Int(b[4]) {
            guard i + 2 <= b.count else { return nil }
            let n = Int(b[i]) << 8 | Int(b[i + 1])
            i += 2
            guard i + n <= b.count else { return nil }
            sets.append(Data(b[i..<i + n]))
            i += n
        }
        return sets.count >= 2 ? (w, h, sets) : nil
    }
}

/// Référence faible vers le flux, passée aux rappels de réception.
private final class DeviceVideoOwner: @unchecked Sendable {
    weak var stream: DeviceVideoStream?
    init(_ stream: DeviceVideoStream) { self.stream = stream }
}

/// Décodage hors thread principal : paquets du démon en CMSampleBuffer, donnés au renderer.
/// Appelé depuis un seul rappel de réception à la fois ; le verrou couvre `reset` (principal).
final class DeviceVideoPipe: @unchecked Sendable {
    enum Event: Sendable {
        case size(CGSize)
        case rendered
        case fps(Double)
        case needKeyframe
    }

    private let layer: AVSampleBufferDisplayLayer
    private let lock = NSLock()
    private var format: CMVideoFormatDescription?
    private var size: CGSize?
    private var rendered = false
    private var frames = 0
    private var windowStart: CFTimeInterval = 0

    init(layer: AVSampleBufferDisplayLayer) { self.layer = layer }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        format = nil
        rendered = false
        frames = 0
        windowStart = 0
    }

    func ingest(_ d: Data) -> [Event] {
        guard let kind = d.first else { return [] }
        lock.lock(); defer { lock.unlock() }
        if kind == 1 { return setFormat(d.dropFirst()) }
        if kind == 2 { return enqueue(d.dropFirst()) }
        return []
    }

    private func setFormat(_ d: Data) -> [Event] {
        guard let p = DeviceVideoStream.parseFormat(Data(d)) else { return [] }
        var fmt: CMFormatDescription?
        let status = p.sets.withUnsafeBufferPointers { ptrs, sizes in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: ptrs.count,
                parameterSetPointers: ptrs.baseAddress!, parameterSetSizes: sizes.baseAddress!,
                nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
        }
        guard status == noErr, let fmt else { return [] }
        format = fmt
        let s = CGSize(width: p.width, height: p.height)
        guard s != size else { return [] }
        size = s
        return [.size(s)]
    }

    private func enqueue(_ d: Data) -> [Event] {
        guard let format, d.count > 9 else { return [] }
        let key = d[d.startIndex] & 1 == 1
        let nal = d.dropFirst(9)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: nal.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: nal.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return [] }
        let copied = nal.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: nal.count)
        }
        guard copied == noErr else { return [] }
        var sample: CMSampleBuffer?
        var sampleSize = nal.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample) == noErr,
              let sample else { return [] }
        if let a = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(a) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(a, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !key {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        var events: [Event] = []
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed {
            // Décodeur perdu (retour d'arrière-plan) : on repart d'une image clé.
            renderer.flush()
            events.append(.needKeyframe)
            if !key { return events }
        }
        renderer.enqueue(sample)
        if !rendered { rendered = true; events.append(.rendered) }
        let now = CACurrentMediaTime()
        if windowStart == 0 { windowStart = now }
        frames += 1
        if now - windowStart >= 0.5 {
            events.append(.fps((Double(frames) / (now - windowStart)).rounded()))
            frames = 0
            windowStart = now
        }
        return events
    }
}

private extension Array where Element == Data {
    /// Pointeurs et tailles stables des jeux de paramètres, le temps de l'appel.
    func withUnsafeBufferPointers<R>(_ body: (UnsafeBufferPointer<UnsafePointer<UInt8>>, UnsafeBufferPointer<Int>) -> R) -> R {
        let copies = map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: Swift.max(d.count, 1))
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { copies.forEach { $0.deallocate() } }
        let ptrs = copies.map { UnsafePointer($0) }
        let sizes = map(\.count)
        return ptrs.withUnsafeBufferPointer { p in sizes.withUnsafeBufferPointer { s in body(p, s) } }
    }
}

extension FondationStoreViewModel {
    /// Flux vidéo d'un simulateur iOS sur ce démon.
    public func deviceVideoStream(_ id: String, profile: DeviceVideoStream.Profile = .focus) -> DeviceVideoStream {
        let base = ProcessInfo.processInfo.environment["FONDATION_DEVICES_URL"].flatMap(URL.init(string:)) ?? baseURL
        return DeviceVideoStream(session: session, base: base, deviceId: id, relay: !Self.isLocalHost(base.host),
                                 profile: profile)
    }

    /// Hôte du réseau local (pur, testé) : localhost, .local, IPv4 privée ou lien local.
    public nonisolated static func isLocalHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        if h == "localhost" || h.hasSuffix(".local") || h == "::1" || h.hasPrefix("fe80:") { return true }
        let p = h.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || p[0] == 127 || (p[0] == 192 && p[1] == 168) || (p[0] == 172 && (16...31).contains(p[1]))
            || (p[0] == 169 && p[1] == 254) || (p[0] == 100 && (64...127).contains(p[1]))
    }
}

// MARK: - Vue

#if os(macOS)
public struct DeviceVideoLayerView: NSViewRepresentable {
    let stream: DeviceVideoStream
    let turn: DeviceScreenTurn
    public init(stream: DeviceVideoStream, turn: DeviceScreenTurn = .none) { self.stream = stream; self.turn = turn }
    public func makeNSView(context: Context) -> LayerHost {
        let v = LayerHost()
        v.wantsLayer = true
        v.layer = CALayer()
        v.hosted = stream.layer
        v.layer?.addSublayer(stream.layer)
        return v
    }
    public func updateNSView(_ v: LayerHost, context: Context) { v.turn = turn; v.needsLayout = true }

    /// Le calque vidéo suit la vue sans animation implicite (pas de traîne au redimensionnement).
    public final class LayerHost: NSView {
        public var hosted: CALayer?
        var turn: DeviceScreenTurn = .none
        public override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // A layer-backed NSView is y-up: a positive angle turns counterclockwise on screen.
            hosted?.place(in: bounds, turn: turn, angle: -turn.degrees * .pi / 180)
            CATransaction.commit()
        }
    }
}
#else
public struct DeviceVideoLayerView: UIViewRepresentable {
    let stream: DeviceVideoStream
    let turn: DeviceScreenTurn
    public init(stream: DeviceVideoStream, turn: DeviceScreenTurn = .none) { self.stream = stream; self.turn = turn }
    public func makeUIView(context: Context) -> LayerHost {
        let v = LayerHost()
        v.hosted = stream.layer
        v.layer.addSublayer(stream.layer)
        v.isUserInteractionEnabled = false
        return v
    }
    public func updateUIView(_ v: LayerHost, context: Context) { v.turn = turn; v.setNeedsLayout() }

    public final class LayerHost: UIView {
        public var hosted: CALayer?
        var turn: DeviceScreenTurn = .none
        public override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted?.place(in: bounds, turn: turn, angle: turn.degrees * .pi / 180)
            CATransaction.commit()
        }
    }
}
#endif

extension CALayer {
    /// Fills `rect`, turned a quarter when the device's UI is landscape on a portrait video:
    /// the layer keeps the framebuffer's axes (swapped size) and rotates about its center.
    func place(in rect: CGRect, turn: DeviceScreenTurn, angle: Double) {
        setAffineTransform(.identity)
        guard turn != .none else { frame = rect; return }
        bounds = CGRect(x: 0, y: 0, width: rect.height, height: rect.width)
        position = CGPoint(x: rect.midX, y: rect.midY)
        setAffineTransform(CGAffineTransform(rotationAngle: angle))
    }
}
