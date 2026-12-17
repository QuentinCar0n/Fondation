import Foundation

// Remote desktop events, helper to daemon, kind 6 (spec 2026-12-16 section 5.1). One UTF-8
// JSON object per packet.

/// One display as the hello event lists it. `width` and `height` are in points.
public struct DesktopDisplay: Codable, Sendable, Equatable {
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
}

/// The two grants the remote desktop needs, as the hello event reports them.
public struct DesktopPermissions: Codable, Sendable, Equatable {
    public var screenRecording: Bool
    public var accessibility: Bool

    public init(screenRecording: Bool, accessibility: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
    }
}

/// `code` of the error event.
public enum DesktopErrorCode: String, Codable, Sendable, Equatable {
    case permissionMissing = "permission_missing"
    case captureFailed = "capture_failed"
    case encoderFailed = "encoder_failed"
}

/// The person's answer to a remote desktop request (or its absence).
public enum DesktopConsentAnswer: String, Sendable, Equatable {
    case allowOnce = "allow_once"
    case always
    case deny
    case timeout

    public var granted: Bool { self == .allowOnce || self == .always }
}

/// A kind 6 event.
public enum DesktopEvent: Sendable, Equatable {
    case hello(permissions: DesktopPermissions, displays: [DesktopDisplay])
    case consent(session: String, answer: DesktopConsentAnswer)
    case state(capturing: Bool, locked: Bool, display: UInt32)
    case error(code: DesktopErrorCode, message: String)
    case stopRequested

    public static let version = 1

    /// The JSON text of the event (keys sorted, so the output is stable).
    public func json() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data?
        switch self {
        case .hello(let permissions, let displays):
            data = try? encoder.encode(
                Hello(version: Self.version, permissions: permissions, displays: displays))
        case .consent(let session, let answer):
            data = try? encoder.encode(
                Consent(
                    session: session, granted: answer.granted, always: answer == .always,
                    timeout: answer == .timeout))
        case .state(let capturing, let locked, let display):
            data = try? encoder.encode(State(capturing: capturing, locked: locked, display: display))
        case .error(let code, let message):
            data = try? encoder.encode(ErrorBody(code: code, message: message))
        case .stopRequested:
            data = try? encoder.encode(Bare(type: "stop_requested"))
        }
        return data ?? Data(#"{"type":"error","code":"capture_failed","message":"encode"}"#.utf8)
    }

    /// The whole kind 6 frame.
    public func packet() -> Data { DesktopPackets.frame(.event, json()) }

    private struct Hello: Encodable {
        var type = "hello"
        var version: Int
        var permissions: DesktopPermissions
        var displays: [DesktopDisplay]
    }

    private struct Consent: Encodable {
        var type = "consent"
        var session: String
        var granted: Bool
        var always: Bool
        var timeout: Bool
    }

    private struct State: Encodable {
        var type = "state"
        var capturing: Bool
        var locked: Bool
        var display: UInt32
    }

    private struct ErrorBody: Encodable {
        var type = "error"
        var code: DesktopErrorCode
        var message: String
    }

    private struct Bare: Encodable {
        var type: String
    }
}
