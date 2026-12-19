import Foundation
import FondationKit

// Bureau à distance (spec 2026-12-16-remote-desktop-design.md, 5.2) : lecture pure des messages
// du socket `/api/desktop/stream`. Binaire : `[u8 kind]` puis la charge utile du helper, sans
// champ de longueur (un message WebSocket par paquet). Texte : JSON `hello`, `state`, `pong`.

/// Codec annoncé par le paquet « format ».
public enum DesktopCodec: UInt8, Sendable, Equatable {
    case h264 = 1
    case hevc = 2

    /// Jeux de paramètres attendus : SPS, PPS pour H.264 ; VPS, SPS, PPS pour HEVC.
    public var parameterSetCount: Int { self == .hevc ? 3 : 2 }
}

/// Paquet « format » (kind 1) : codec, taille en pixels, jeux de paramètres.
public struct DesktopFormat: Sendable, Equatable {
    public var codec: DesktopCodec
    public var width: Int
    public var height: Int
    public var parameterSets: [Data]

    public init(codec: DesktopCodec, width: Int, height: Int, parameterSets: [Data]) {
        self.codec = codec
        self.width = width
        self.height = height
        self.parameterSets = parameterSets
    }
}

/// Paquet « frame » (kind 2) : drapeaux, heure de capture, unités NAL préfixées par 4 octets.
public struct DesktopFrame: Sendable, Equatable {
    public var keyframe: Bool
    /// Heure de capture, en microsecondes (horloge du Mac).
    public var captureTimeUs: UInt64
    /// Unités NAL au format AVCC/HVCC (longueur big endian sur 4 octets), telles que reçues.
    public var nal: Data

    public init(keyframe: Bool, captureTimeUs: UInt64, nal: Data) {
        self.keyframe = keyframe
        self.captureTimeUs = captureTimeUs
        self.nal = nal
    }
}

public enum DesktopPacket: Sendable, Equatable {
    case format(DesktopFormat)
    case frame(DesktopFrame)
    case clipboard(String)
    /// Position du pointeur du Mac (kind 4), de 0 à 1 dans l'écran capturé.
    case cursor(CGPoint)
}

/// Écran du Mac annoncé par `hello` (et par `/api/desktop/status`).
public struct DesktopDisplay: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: UInt32
    public var name: String
    public var width: Int
    public var height: Int
    public var main: Bool

    public init(id: UInt32, name: String, width: Int, height: Int, main: Bool) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.main = main
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UInt32.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Display \(id)"
        width = (try? c.decodeIfPresent(Int.self, forKey: .width)) ?? 0
        height = (try? c.decodeIfPresent(Int.self, forKey: .height)) ?? 0
        main = (try? c.decodeIfPresent(Bool.self, forKey: .main)) ?? false
    }
}

/// État de session envoyé par le démon (`{"type":"state","state":s}`).
public enum DesktopServerState: String, Sendable, Equatable {
    case disabled
    case waitingConsent = "waiting_consent"
    case live
    case denied
    /// Appareil appairé pas encore autorisé sur le Mac (tunnel Fondation Connect).
    case notAllowed = "not_allowed"
    case locked
    case permissionMissing = "permission_missing"
    case unavailable
    case stopped
}

/// Ce que montre l'appareil pendant qu'il attend la réponse du Mac (`waiting_consent`).
public struct DesktopWaitInfo: Sendable, Equatable {
    /// Nom du Mac (vide : démon plus ancien).
    public var mac: String
    /// Durée totale et restante de la demande, en ms (0 : inconnues).
    public var timeoutMs: Int
    public var remainingMs: Int
    /// L'appareil est déjà autorisé (il attend à cause de « Ask every time »).
    public var known: Bool

    public init(mac: String = "", timeoutMs: Int = 0, remainingMs: Int = 0, known: Bool = true) {
        self.mac = mac
        self.timeoutMs = timeoutMs
        self.remainingMs = remainingMs
        self.known = known
    }
}

/// Message texte du démon.
public enum DesktopServerMessage: Sendable, Equatable {
    case hello(displays: [DesktopDisplay], display: UInt32?)
    case state(DesktopServerState, message: String?)
    case pong(t: Double)
}

public enum DesktopPackets {
    /// Message binaire complet (kind compris). `nil` : kind inconnu ou paquet tronqué.
    public static func parse(_ d: Data) -> DesktopPacket? {
        guard let kind = d.first else { return nil }
        let payload = d.dropFirst()
        switch kind {
        case 1: return parseFormat(payload).map(DesktopPacket.format)
        case 2: return parseFrame(payload).map(DesktopPacket.frame)
        case 4: return parseCursor(payload).map(DesktopPacket.cursor)
        case 5: return String(data: Data(payload), encoding: .utf8).map(DesktopPacket.clipboard)
        default: return nil
        }
    }

    /// Charge utile « cursor » : x et y en u16 big endian, 0 à 65535 pour 0 à 1. Autre taille : `nil`.
    public static func parseCursor(_ d: Data) -> CGPoint? {
        let b = [UInt8](d)
        guard b.count == 4 else { return nil }
        let x = Double(Int(b[0]) << 8 | Int(b[1])) / 65535, y = Double(Int(b[2]) << 8 | Int(b[3])) / 65535
        return CGPoint(x: x, y: y)
    }

    /// Charge utile « format » : u8 codec, u16 largeur, u16 hauteur, u8 nombre, puis nombre fois
    /// (u16 taille, jeu de paramètres). Refuse un codec inconnu ou des jeux manquants.
    public static func parseFormat(_ d: Data) -> DesktopFormat? {
        let b = [UInt8](d)
        guard b.count >= 6, let codec = DesktopCodec(rawValue: b[0]) else { return nil }
        let w = Int(b[1]) << 8 | Int(b[2]), h = Int(b[3]) << 8 | Int(b[4])
        let count = Int(b[5])
        var i = 6
        var sets: [Data] = []
        for _ in 0..<count {
            guard i + 2 <= b.count else { return nil }
            let n = Int(b[i]) << 8 | Int(b[i + 1])
            i += 2
            guard n > 0, i + n <= b.count else { return nil }
            sets.append(Data(b[i..<i + n]))
            i += n
        }
        guard sets.count >= codec.parameterSetCount, w > 0, h > 0 else { return nil }
        return DesktopFormat(codec: codec, width: w, height: h, parameterSets: sets)
    }

    /// Charge utile « frame » : u8 drapeaux (bit 0 image clé), u64 heure de capture, puis les
    /// unités NAL. Les longueurs doivent couvrir exactement le reste du paquet.
    public static func parseFrame(_ d: Data) -> DesktopFrame? {
        guard d.count > 9 else { return nil }
        let s = d.startIndex
        let key = d[s] & 1 == 1
        var t: UInt64 = 0
        for k in 1...8 { t = t << 8 | UInt64(d[s + k]) }
        let nal = Data(d[(s + 9)...])
        guard nalUnits(nal) != nil else { return nil }
        return DesktopFrame(keyframe: key, captureTimeUs: t, nal: nal)
    }

    /// Découpe des unités NAL préfixées par une longueur de 4 octets. `nil` si mal formé.
    public static func nalUnits(_ d: Data) -> [Data]? {
        let b = [UInt8](d)
        var i = 0
        var out: [Data] = []
        while i < b.count {
            guard i + 4 <= b.count else { return nil }
            let n = Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
            i += 4
            guard n > 0, i + n <= b.count else { return nil }
            out.append(Data(b[i..<i + n]))
            i += n
        }
        return out.isEmpty ? nil : out
    }

    /// Détails de `waiting_consent` (`nil` pour un autre message).
    public static func waitInfo(_ s: String) -> DesktopWaitInfo? {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any],
              o["type"] as? String == "state", o["state"] as? String == "waiting_consent" else { return nil }
        let timeout = (o["timeout_ms"] as? NSNumber)?.intValue ?? 0
        return DesktopWaitInfo(mac: o["mac"] as? String ?? "", timeoutMs: timeout,
                               remainingMs: (o["remaining_ms"] as? NSNumber)?.intValue ?? timeout,
                               known: (o["known"] as? Bool) ?? true)
    }

    /// `reason` d'un état (`timeout` : personne n'a répondu sur le Mac).
    public static func stateReason(_ s: String) -> String? {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any],
              o["type"] as? String == "state" else { return nil }
        return o["reason"] as? String
    }

    /// Message texte du démon. Types inconnus ignorés (`nil`).
    public static func parseText(_ s: String) -> DesktopServerMessage? {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { return nil }
        switch o["type"] as? String {
        case "hello":
            var displays: [DesktopDisplay] = []
            if let arr = o["displays"], let data = try? JSONSerialization.data(withJSONObject: arr) {
                displays = (try? JSONDecoder().decode([DesktopDisplay].self, from: data)) ?? []
            }
            return .hello(displays: displays, display: (o["display"] as? NSNumber)?.uint32Value)
        case "state":
            guard let raw = o["state"] as? String, let st = DesktopServerState(rawValue: raw) else { return nil }
            return .state(st, message: o["message"] as? String)
        case "pong":
            return .pong(t: (o["t"] as? NSNumber)?.doubleValue ?? 0)
        default:
            return nil
        }
    }
}
