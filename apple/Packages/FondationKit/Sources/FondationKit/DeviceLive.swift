import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Panneau Device, partie « live » partagée Mac et iOS : flux de frames long-pollé
// (`/api/devices/{id}/frame`, renvoyé seulement quand l'écran change), entrée tactile et texte
// (`/api/devices/{id}/input`, exécutée par agent-device dans la même session que l'agent),
// état de la toolchain et appareil mis en avant par le dernier `device_open` d'un agent.

public struct DeviceToolchainStatus: Decodable, Equatable, Sendable {
    public struct AgentDevice: Decodable, Equatable, Sendable {
        public let installed: Bool
        public let version: String?
        public let source: String?
        public let reason: String?
    }
    public struct Availability: Decodable, Equatable, Sendable {
        public let available: Bool
        public let reason: String?
    }
    public let input: Bool
    public let agentDevice: AgentDevice
    public let android: Availability
    public let remoteHosts: Availability?
    public let agentAccess: Bool?
}

public struct DeviceFocus: Decodable, Equatable, Sendable {
    public let deviceId: String
    public let threadId: String?
    public let at: Int64
}

public enum DeviceFrameResult: Sendable {
    case frame(Data, tag: String)
    case unchanged
    case failed(String?)
}

extension FondationStoreViewModel {
    private var deviceLiveBaseURL: URL {
        ProcessInfo.processInfo.environment["FONDATION_DEVICES_URL"].flatMap(URL.init(string:)) ?? baseURL
    }

    /// Prochaine frame différente de `since` (le démon la retient jusqu'à `waitMs`).
    public func fetchDeviceFrame(_ id: String, since: String?, waitMs: Int = 1500) async -> DeviceFrameResult {
        var c = URLComponents(url: deviceLiveBaseURL.appendingPathComponent("api/devices/\(id)/frame"),
                              resolvingAgainstBaseURL: false)
        var q = [URLQueryItem(name: "waitMs", value: String(waitMs))]
        if let since { q.append(URLQueryItem(name: "since", value: since)) }
        c?.queryItems = q
        guard let url = c?.url else { return .failed(nil) }
        var req = URLRequest(url: url)
        req.timeoutInterval = Double(waitMs) / 1000 + 20
        guard let (data, resp) = try? await session.data(for: req), let http = resp as? HTTPURLResponse else {
            return .failed(nil)
        }
        switch http.statusCode {
        case 200:
            let tag = (http.value(forHTTPHeaderField: "ETag") ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return .frame(data, tag: tag)
        case 304:
            return .unchanged
        case 404:
            // Démon plus ancien sans flux : capture simple.
            if let d = await fetchDeviceScreenshot(id) { return .frame(d, tag: String(d.hashValue)) }
            return .failed(nil)
        default:
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            return .failed(obj?["error"] as? String)
        }
    }

    /// Tap, swipe, texte, touche ou ouverture d'app. Renvoie l'erreur éventuelle.
    @discardableResult
    public func deviceInput(_ id: String, _ body: [String: Any]) async -> String? {
        var req = URLRequest(url: deviceLiveBaseURL.appendingPathComponent("api/devices/\(id)/input"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await session.data(for: req), let http = resp as? HTTPURLResponse else {
            return "The device host is unreachable."
        }
        if (200..<300).contains(http.statusCode) {
            await refreshDeviceEvents(id)
            return nil
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let e = obj["error"] as? String {
            return e
        }
        return http.statusCode == 404 ? "This Fondation host does not support device input yet." : "Device input failed (\(http.statusCode))."
    }

    public func deviceToolchain() async -> DeviceToolchainStatus? {
        guard let (d, resp) = try? await session.data(from: deviceLiveBaseURL.appendingPathComponent("api/devices/toolchain")),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(DeviceToolchainStatus.self, from: d)
    }

    /// Capture saved to Downloads, or the HTTP status of the failed capture
    /// (T3 "Screenshot capture failed (<status>). Try again.").
    public func captureDeviceScreenshot(_ id: String, name: String) async -> (url: URL?, status: Int?) {
        guard let (d, resp) = try? await session.data(from: deviceLiveBaseURL.appendingPathComponent("api/devices/\(id)/screenshot")),
              let http = resp as? HTTPURLResponse else { return (nil, nil) }
        guard (200..<300).contains(http.statusCode), !d.isEmpty else { return (nil, http.statusCode) }
        let safe = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" })
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("\(safe)-\(ms).png")
        do { try d.write(to: url) } catch { return (nil, nil) }
        return (url, nil)
    }

    /// Installe agent-device (npm, version épinglée, comme T3). Renvoie l'erreur éventuelle.
    public func installDeviceToolchain() async -> String? {
        var req = URLRequest(url: deviceLiveBaseURL.appendingPathComponent("api/devices/toolchain/install"))
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        guard let (data, resp) = try? await session.data(for: req), let http = resp as? HTTPURLResponse else {
            return "The device host is unreachable."
        }
        if (200..<300).contains(http.statusCode) { return nil }
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (obj?["error"] as? String) ?? "Install failed (\(http.statusCode))."
    }

    /// Appareil ouvert par le dernier `device_open` d'un agent (le panneau le suit, comme T3).
    public func deviceFocus() async -> DeviceFocus? {
        guard let (d, _) = try? await session.data(from: deviceLiveBaseURL.appendingPathComponent("api/devices/focus")) else {
            return nil
        }
        return try? JSONDecoder().decode(DeviceFocus.self, from: d)
    }
}

// MARK: - File d'entrée

/// Envoie l'entrée du panneau dans l'ordre (texte puis Retour, tap puis swipe) : chaque envoi
/// attend le précédent. Des `Task` indépendantes pouvaient arriver dans le désordre.
@MainActor
public final class DeviceInputQueue {
    private var tail: Task<Void, Never>?
    public init() {}

    public func send(_ body: [String: Any], to perform: @escaping @MainActor ([String: Any]) async -> Void) {
        let previous = tail
        let payload = DeviceInputPayload(body)
        tail = Task { @MainActor in
            await previous?.value
            await perform(payload.body)
        }
    }
}

/// `[String: Any]` ne traverse pas les frontières de concurrence : copie figée, envoyée telle quelle.
private struct DeviceInputPayload: @unchecked Sendable {
    let body: [String: Any]
    init(_ body: [String: Any]) { self.body = body }
}

// MARK: - Écran tactile

#if os(macOS)
public typealias DevicePlatformImage = NSImage
#else
public typealias DevicePlatformImage = UIImage
#endif

/// Quarter turn the panel gives a simulator's picture so landscape content shows upright: the
/// live video keeps the framebuffer's portrait axes while the device's UI turned (pure, tested).
public enum DeviceScreenTurn: Equatable, Sendable {
    /// `left`: the device turned landscape-left (its top to the left, content drawn sideways).
    case none, left, right

    /// The turn a picture of `size` needs for a device the daemon confirmed in `orientation`
    /// ("portrait", "landscapeLeft", "landscapeRight"). A picture already wider than tall (a
    /// JPEG frame simctl rotated) needs none.
    public static func needed(orientation: String, picture size: CGSize?) -> DeviceScreenTurn {
        guard let size, size.height > size.width else { return .none }
        switch orientation {
        case "landscapeLeft": return .left
        case "landscapeRight": return .right
        default: return .none
        }
    }

    public var degrees: Double {
        switch self {
        case .none: return 0
        case .left: return -90
        case .right: return 90
        }
    }

    /// A point in fractions of the shown (turned) picture, in fractions of the framebuffer.
    public func deviceNormalized(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
        switch self {
        case .none: return (x, y)
        case .left: return (1 - y, x)
        case .right: return (y, 1 - x)
        }
    }
}

/// Image de l'appareil qui transforme clic / doigt en tap, appui long, glisser en swipe (rapide)
/// ou en pan (lent, défilement précis), et remontée depuis le bas en Home, en fractions de
/// l'écran (le démon convertit en points de l'appareil, orientation de la frame comprise).
/// L'image remplit l'espace en gardant ses proportions.
public struct DeviceTouchScreen: View {
    let image: DevicePlatformImage?
    let cornerRadius: CGFloat
    let onInput: ([String: Any]) -> Void
    /// Flux vidéo en direct : quand il tourne, il remplace l'image et reçoit les touches en direct.
    let live: DeviceVideoStream?
    /// Turn applied to the picture and, the other way, to touches (landscape on a portrait video).
    let turn: DeviceScreenTurn
    @State private var dragStartedAt: Date?
    /// Le geste en cours part en direct (down, move, up) sur le socket du flux.
    @State private var liveTouch = false
    @State private var lastSent: CGPoint?
    @State private var ripple: CGPoint?
    @State private var trail: (CGPoint, CGPoint)?

    /// Image déjà décodée (préférée : pas de décodage JPEG à chaque rendu).
    public init(image: DevicePlatformImage?, live: DeviceVideoStream? = nil, cornerRadius: CGFloat = 22,
                turn: DeviceScreenTurn = .none, onInput: @escaping ([String: Any]) -> Void) {
        self.image = image
        self.live = live
        self.turn = turn
        self.cornerRadius = cornerRadius
        self.onInput = onInput
    }

    public init(data: Data?, cornerRadius: CGFloat = 22, onInput: @escaping ([String: Any]) -> Void) {
        self.init(image: data.flatMap { DeviceFrameDecoder.decode($0) }, cornerRadius: cornerRadius, onInput: onInput)
    }

    private var streaming: Bool { live?.state == .live }

    private var aspect: CGFloat? {
        let size: CGSize? = streaming ? live?.videoSize : image?.size
        guard let size, size.width > 0, size.height > 0 else { return nil }
        return turn == .none ? size.width / size.height : size.height / size.width
    }

    public var body: some View {
        GeometryReader { geo in
            let ratio = aspect ?? 0.46
            let fit = Self.fitted(container: geo.size, aspect: ratio)
            ZStack(alignment: .topLeading) {
                picture
                    .frame(width: fit.width, height: fit.height)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                if let t = trail {
                    Path { p in p.move(to: t.0); p.addLine(to: t.1) }
                        .stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .allowsHitTesting(false)
                }
                if let p = ripple {
                    // Retour discret et bref : un petit anneau, pas une pastille qui masque l'écran.
                    Circle().stroke(Color.white.opacity(0.5), lineWidth: 1.5).frame(width: 18, height: 18)
                        .position(p).allowsHitTesting(false).transition(.opacity)
                }
            }
            .frame(width: fit.width, height: fit.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        if dragStartedAt == nil {
                            dragStartedAt = Date()
                            // Touches en direct, sauf la remontée depuis le bord bas (Home) gérée à la fin.
                            let s = Self.norm(v.startLocation, fit)
                            liveTouch = streaming && (live?.directTouch ?? false) && !(s.y >= 0.95 && fit.height > fit.width)
                            if liveTouch {
                                let d = turn.deviceNormalized(s.x, s.y)
                                live?.touch("down", x: d.x, y: d.y)
                                lastSent = v.startLocation
                            }
                        }
                        let moved = hypot(v.translation.width, v.translation.height)
                        if liveTouch {
                            if let l = lastSent, hypot(v.location.x - l.x, v.location.y - l.y) >= 2 {
                                let p = Self.norm(v.location, fit)
                                let d = turn.deviceNormalized(p.x, p.y)
                                live?.touch("move", x: d.x, y: d.y)
                                lastSent = v.location
                            }
                        } else {
                            trail = moved >= 8 ? (v.startLocation, v.location) : nil
                        }
                    }
                    .onEnded { v in
                        let ms = Int(Date().timeIntervalSince(dragStartedAt ?? Date()) * 1000)
                        dragStartedAt = nil
                        trail = nil
                        if liveTouch {
                            let p = Self.norm(v.location, fit)
                            let d = turn.deviceNormalized(p.x, p.y)
                            live?.touch("up", x: d.x, y: d.y)
                            liveTouch = false
                            lastSent = nil
                        } else {
                            onInput(Self.input(start: v.startLocation, end: v.location, size: fit, durationMs: ms, turn: turn))
                        }
                        if hypot(v.location.x - v.startLocation.x, v.location.y - v.startLocation.y) < 8 {
                            flash(v.location)
                        }
                    }
            )
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
            .accessibilityElement()
            .accessibilityLabel("Device screen")
            .accessibilityHint("Tap to touch the device. Drag to swipe or scroll. Touch and hold to long press.")
            .accessibilityAddTraits(.allowsDirectInteraction)
        }
    }

    @ViewBuilder private var picture: some View {
        if let live, streaming {
            DeviceVideoLayerView(stream: live, turn: turn)
        } else {
            GeometryReader { g in
                let swap = turn != .none
                still
                    .frame(width: swap ? g.size.height : g.size.width, height: swap ? g.size.width : g.size.height)
                    .rotationEffect(.degrees(turn.degrees))
                    .position(x: g.size.width / 2, y: g.size.height / 2)
            }
        }
    }

    @ViewBuilder private var still: some View {
        #if os(macOS)
        if let image { Image(nsImage: image).resizable().interpolation(.high).antialiased(true) } else { Color(white: 0.08) }
        #else
        if let image { Image(uiImage: image).resizable().interpolation(.high).antialiased(true) } else { Color(white: 0.08) }
        #endif
    }

    private func flash(_ p: CGPoint) {
        withAnimation(.easeOut(duration: 0.06)) { ripple = p }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            withAnimation(.easeOut(duration: 0.12)) { ripple = nil }
        }
    }

    /// Geste du doigt en entrée du démon (pur, testé) : tap, appui long (≥ 450 ms sur place),
    /// Home (remontée depuis le bas de l'écran, comme l'indicateur d'accueil), sinon swipe avec sa
    /// durée (le démon en fait un fling ou un pan qui suit le doigt).
    /// `turn`: the gesture is read on the shown picture, the fractions sent are the framebuffer's.
    public static func input(start: CGPoint, end: CGPoint, size: CGSize, durationMs: Int,
                             turn: DeviceScreenTurn = .none) -> [String: Any] {
        let shownStart = norm(start, size)
        let shownEnd = norm(end, size)
        let s = turn.deviceNormalized(shownStart.x, shownStart.y)
        let e = turn.deviceNormalized(shownEnd.x, shownEnd.y)
        let moved = hypot(end.x - start.x, end.y - start.y)
        if moved < 8 {
            if durationMs >= 450 { return ["type": "tap", "x": s.x, "y": s.y, "holdMs": min(durationMs, 2000)] }
            return ["type": "tap", "x": s.x, "y": s.y]
        }
        if turn == .none && s.y >= 0.95 && e.y <= s.y - 0.12 && abs(e.x - s.x) < 0.3 && size.height > size.width {
            return ["type": "key", "key": "home"]
        }
        return ["type": "swipe", "x1": s.x, "y1": s.y, "x2": e.x, "y2": e.y, "durationMs": max(durationMs, 1)]
    }

    static func fitted(container: CGSize, aspect: CGFloat) -> CGSize {
        guard container.width > 0, container.height > 0, aspect > 0 else { return .zero }
        if container.width / container.height > aspect {
            return CGSize(width: container.height * aspect, height: container.height)
        }
        return CGSize(width: container.width, height: container.width / aspect)
    }

    static func norm(_ p: CGPoint, _ size: CGSize) -> (x: Double, y: Double) {
        guard size.width > 0, size.height > 0 else { return (0, 0) }
        return (Double(min(max(p.x / size.width, 0), 1)), Double(min(max(p.y / size.height, 0), 1)))
    }
}

/// Décodage d'une frame hors du rendu (JPEG du démon, PNG d'un démon ancien).
public enum DeviceFrameDecoder {
    public static func decode(_ data: Data) -> DevicePlatformImage? {
        #if os(macOS)
        return NSImage(data: data)
        #else
        guard let img = UIImage(data: data) else { return nil }
        // Décodage forcé ici (tâche de fond), pas au premier affichage sur le thread principal.
        return img.preparingForDisplay() ?? img
        #endif
    }
}

/// Champ « Type on device » : le texte part dans le champ focalisé de l'appareil ; Retour (clavier
/// ou bouton) envoie d'abord le texte en attente, puis Entrée. Les deux passent par la même file.
public struct DeviceTypeBar: View {
    @Environment(\.colorScheme) private var scheme
    @State private var text = ""
    @FocusState private var focused: Bool
    let onInput: ([String: Any]) -> Void

    public init(onInput: @escaping ([String: Any]) -> Void) { self.onInput = onInput }

    public var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "keyboard").font(.system(size: 12)).foregroundStyle(.secondary)
            TextField("Type on device", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($focused)
                .onSubmit { sendAndReturn() }
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.send)
                #endif
            if !text.isEmpty {
                Button { send() } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 16, weight: .medium))
                }
                .buttonStyle(.plain)
                .help("Type the text on the device")
                .accessibilityLabel("Type the text on the device")
            }
            Button { sendAndReturn() } label: {
                Image(systemName: "return").font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)
            .help("Press Return on the device")
            .accessibilityLabel("Press Return on the device")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .modifier(DeviceGlass())
    }

    private func send() {
        let t = text
        guard !t.isEmpty else { return }
        text = ""
        onInput(["type": "text", "text": t])
    }

    private func sendAndReturn() {
        send()
        onInput(["type": "key", "key": "enter"])
        #if os(iOS)
        focused = true // le clavier reste ouvert pour la ligne suivante
        #endif
    }
}

/// Fond verre (Liquid Glass quand le système l'a, sinon matériau fin).
struct DeviceGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content.background(.thinMaterial, in: Capsule())
        }
    }
}
