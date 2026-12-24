import Foundation

/// What the line above the field says during a take (#18): the connection to the engine is lost, no engine can be
/// used, or the audio can't be saved. Each case says only what is true.
public enum DictationTrouble: Equatable, Sendable {
    /// `saved`: the audio is in the journal and waits for the connection.
    case connection(saved: Bool)
    /// The Mac answers but has nothing to transcribe with, or Apple has no language model. The audio is in the journal.
    case engine
    /// The disk refuses the audio. `full`: there is no room left.
    case storage(full: Bool)

    public var isConnection: Bool { if case .connection = self { true } else { false } }

    /// On screen, in one line of an iPhone composer.
    public var line: String {
        switch self {
        case .connection(let saved): saved ? "Connection unstable. Your audio is saved." : "Connection unstable."
        case .engine: "No engine available. Your audio is saved."
        case .storage(let full): full ? "Storage full. New audio isn\u{2019}t saved." : "New audio can\u{2019}t be saved."
        }
    }

    /// The full sentence, for VoiceOver.
    public var message: String {
        switch self {
        case .connection(let saved):
            saved ? "Connection unstable. Your audio is saved and will be transcribed when the connection is back."
                : "Connection unstable. The missing words come when the connection is back."
        case .engine:
            "No engine available. Your audio is saved and will be transcribed when an engine is available."
        case .storage(let full):
            (full ? "Storage full. New audio isn\u{2019}t saved" : "New audio can\u{2019}t be saved")
                + ": words not transcribed when you stop are lost."
        }
    }

    /// SF Symbol of the line.
    public var symbol: String {
        switch self {
        case .connection: "wifi.exclamationmark"
        case .engine: "waveform.badge.exclamationmark"
        case .storage: "exclamationmark.triangle"
        }
    }
}

extension Error {
    /// The disk has no room left.
    var isDiskFull: Bool {
        if let e = self as? CocoaError, e.code == .fileWriteOutOfSpace { return true }
        if let e = self as? POSIXError { return e.code == .ENOSPC || e.code == .EDQUOT }
        return ((self as NSError).userInfo[NSUnderlyingErrorKey] as? any Error)?.isDiskFull ?? false
    }
}
