import Foundation

// Remote desktop, daemon to helper (spec 2026-12-16 section 5.1): one JSON object per line on
// `desktop.sock`, with a `type` field. The daemon validates and clamps already; the helper
// clamps again so a bad line can never post an event outside the display or a key code above
// 127.

/// Mouse button of `pointer` and `pointer_delta`.
public enum DesktopButton: String, Sendable, Equatable, CaseIterable {
    case left, right, middle
}

/// `pointer` phase.
public enum DesktopPointerPhase: String, Sendable, Equatable {
    case move, down, up
}

/// Phase of `scroll` and `gesture`.
public enum DesktopPhase: String, Sendable, Equatable {
    case began, changed, ended, none
}

/// Modifier names of `key.mods`.
public enum DesktopModifier: String, Sendable, Equatable, CaseIterable {
    case cmd, opt, ctrl, shift, fn
}

/// Capture and encoder settings of `start` and `rate`.
public struct DesktopStreamSettings: Sendable, Equatable {
    public static let fpsRange = 1...120
    public static let bitrateRange = 100_000...100_000_000
    public static let scaleRange = 0.25...1.0

    public var fps: Int
    public var bitrate: Int
    public var scale: Double

    public init(fps: Int = 60, bitrate: Int = 12_000_000, scale: Double = 1) {
        self.fps = fps.clamped(to: Self.fpsRange)
        self.bitrate = bitrate.clamped(to: Self.bitrateRange)
        self.scale = scale.isFinite ? scale.clamped(to: Self.scaleRange) : 1
    }
}

/// One live viewer session, for the indicator.
public struct DesktopSessionInfo: Sendable, Equatable {
    public var session: String
    public var device: String

    public init(session: String, device: String) {
        self.session = session
        self.device = device
    }
}

/// A decoded daemon command.
public enum DesktopCommand: Sendable, Equatable {
    case hello(version: Int, token: String)
    /// `display` nil: the main display.
    case start(display: UInt32?, settings: DesktopStreamSettings, codec: DesktopCodec)
    /// Fields left out keep their current value.
    case rate(fps: Int?, bitrate: Int?, scale: Double?)
    case keyframe
    case stop
    /// Ask the person at the Mac. `canAlways`: the device can be remembered ("Always allow").
    case consent(session: String, device: String, timeoutMs: Int, canAlways: Bool)
    /// The request was answered elsewhere (the Mac app) or the device gave up: close its panel.
    case consentCancel(session: String)
    case sessions([DesktopSessionInfo])
    /// `x`, `y` in 0...1 of the captured display. `clicks` nil: counted by the helper from
    /// the time and place of the previous press.
    case pointer(phase: DesktopPointerPhase, x: Double, y: Double, button: DesktopButton, clicks: Int?)
    case pointerDelta(dx: Double, dy: Double, buttons: [DesktopButton])
    case scroll(dx: Double, dy: Double, phase: DesktopPhase)
    case key(code: UInt16, down: Bool, mods: [DesktopModifier])
    case text(String)
    case gesture(kind: String, value: Double, phase: DesktopPhase)
    case clipboard(String)
    /// A well formed line whose `type` is not known: dropped by the server.
    case unknown(type: String)

    public static let defaultConsentTimeoutMs = 120_000
    public static let consentTimeoutRange = 1_000...300_000
    /// Most points one `pointer_delta` moves and pixels one `scroll` scrolls, each way.
    public static let maxDelta = 10_000.0
    /// Longest `text` typed and `clipboard` text set, in characters.
    public static let maxTextLength = 4_096
    public static let maxClipboardBytes = 1 << 20

    /// Decodes one line. `nil` when the line is not a JSON object with a string `type`, or when
    /// a required field is missing or out of its domain (a key code above 127, a non finite
    /// coordinate, an unknown phase).
    public static func decode(_ line: String) -> DesktopCommand? {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
            case .object(let o) = value, let type = o["type"]?.stringValue
        else { return nil }
        let f = Fields(o)
        switch type {
        case "hello":
            guard let version = f.int("version"), let token = f.string("token") else { return nil }
            return .hello(version: version, token: token)
        case "start":
            var display: UInt32?
            if let raw = f.int("display") {
                guard let d = UInt32(exactly: raw) else { return nil }
                display = d
            }
            let codec = f.string("codec").flatMap(DesktopCodec.init(name:)) ?? .hevc
            let settings = DesktopStreamSettings(
                fps: f.int("fps") ?? 60, bitrate: f.int("bitrate") ?? 12_000_000,
                scale: f.double("scale") ?? 1)
            return .start(display: display, settings: settings, codec: codec)
        case "rate":
            return .rate(
                fps: f.int("fps")?.clamped(to: DesktopStreamSettings.fpsRange),
                bitrate: f.int("bitrate")?.clamped(to: DesktopStreamSettings.bitrateRange),
                scale: f.double("scale")?.clamped(to: DesktopStreamSettings.scaleRange))
        case "keyframe":
            return .keyframe
        case "stop":
            return .stop
        case "consent":
            guard let session = f.string("session"), let device = f.string("device") else {
                return nil
            }
            let timeout = (f.int("timeout_ms") ?? defaultConsentTimeoutMs)
                .clamped(to: consentTimeoutRange)
            return .consent(
                session: session, device: device, timeoutMs: timeout,
                canAlways: f.bool("can_always") ?? false)
        case "consent_cancel":
            guard let session = f.string("session") else { return nil }
            return .consentCancel(session: session)
        case "sessions":
            let active = (o["active"]?.arrayValue ?? []).compactMap { item -> DesktopSessionInfo? in
                guard let session = item["session"]?.stringValue else { return nil }
                return DesktopSessionInfo(session: session, device: item["device"]?.stringValue ?? "")
            }
            return .sessions(active)
        case "pointer":
            guard let phase = f.string("phase").flatMap(DesktopPointerPhase.init(rawValue:)),
                let x = f.double("x"), let y = f.double("y")
            else { return nil }
            let button = f.string("button").flatMap(DesktopButton.init(rawValue:)) ?? .left
            return .pointer(
                phase: phase, x: x.clamped(to: 0...1), y: y.clamped(to: 0...1), button: button,
                clicks: f.int("clicks")?.clamped(to: 1...3))
        case "pointer_delta":
            guard let dx = f.double("dx"), let dy = f.double("dy") else { return nil }
            let buttons = (o["buttons"]?.arrayValue ?? []).compactMap {
                $0.stringValue.flatMap(DesktopButton.init(rawValue:))
            }
            return .pointerDelta(
                dx: dx.clamped(to: -maxDelta...maxDelta), dy: dy.clamped(to: -maxDelta...maxDelta),
                buttons: buttons)
        case "scroll":
            guard let dx = f.double("dx"), let dy = f.double("dy") else { return nil }
            let phase: DesktopPhase
            if let raw = f.string("phase") {
                guard let p = DesktopPhase(rawValue: raw) else { return nil }
                phase = p
            } else {
                phase = .none
            }
            return .scroll(
                dx: dx.clamped(to: -maxDelta...maxDelta), dy: dy.clamped(to: -maxDelta...maxDelta),
                phase: phase)
        case "key":
            guard let code = f.int("code"), (0...127).contains(code), let down = f.bool("down") else {
                return nil
            }
            var mods: [DesktopModifier] = []
            for m in o["mods"]?.arrayValue ?? [] {
                if let mod = m.stringValue.flatMap(DesktopModifier.init(rawValue:)), !mods.contains(mod) {
                    mods.append(mod)
                }
            }
            return .key(code: UInt16(code), down: down, mods: mods)
        case "text":
            guard let text = f.string("text"), !text.isEmpty else { return nil }
            return .text(String(text.prefix(maxTextLength)))
        case "gesture":
            guard let kind = f.string("kind"), let value = f.double("value") else { return nil }
            let phase = f.string("phase").flatMap(DesktopPhase.init(rawValue:)) ?? .none
            return .gesture(kind: kind, value: value, phase: phase)
        case "clipboard":
            guard let text = f.string("text"), text.utf8.count <= maxClipboardBytes else {
                return nil
            }
            return .clipboard(text)
        default:
            return .unknown(type: type)
        }
    }

    /// True for the commands that post input on the Mac (dropped without an authenticated,
    /// started session).
    public var isInput: Bool {
        switch self {
        case .pointer, .pointerDelta, .scroll, .key, .text, .gesture: return true
        default: return false
        }
    }

    /// Field reader over a decoded object: numbers as `Int` or `Double` whatever their JSON
    /// form, non finite values refused.
    private struct Fields {
        let o: [String: JSONValue]
        init(_ o: [String: JSONValue]) { self.o = o }

        func string(_ k: String) -> String? { o[k]?.stringValue }
        func bool(_ k: String) -> Bool? { o[k]?.boolValue }

        func double(_ k: String) -> Double? {
            switch o[k] {
            case .int(let i): return Double(i)
            case .uint(let u): return Double(u)
            case .double(let d): return d.isFinite ? d : nil
            default: return nil
            }
        }

        func int(_ k: String) -> Int? {
            switch o[k] {
            case .int(let i): return Int(exactly: i)
            case .uint(let u): return Int(exactly: u)
            case .double(let d):
                guard d.isFinite, d.rounded() == d, abs(d) < 9e15 else { return nil }
                return Int(d)
            default: return nil
            }
        }
    }
}

extension Comparable {
    fileprivate func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
