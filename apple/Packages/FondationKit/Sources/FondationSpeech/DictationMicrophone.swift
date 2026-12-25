import Foundation
@preconcurrency import AVFoundation

/// What an opening of the microphone sets up in the audio session (iOS only).
enum DictationActivation: Sendable {
    /// Nothing, the session is active: new input, new format, engine started again.
    case kept
    /// Active again, after an interruption.
    case again
    /// Category, activation and preferred microphone: start, Resume, a new try after a refusal.
    case full
}

/// The microphone under `DictationRecorder`. The system can refuse each opening, so the tests replace it.
protocol DictationMicrophone: AnyObject, Sendable {
    /// Sender of the `AVAudioEngineConfigurationChange` notifications of this microphone.
    var engineObject: AnyObject { get }
    /// Opens the input and starts it, or starts it again. `tap` gives the receiver of the buffers once the
    /// format of the input is known. Throws when the system refuses.
    func open(_ activation: DictationActivation,
              tap: (AVAudioFormat) -> (@Sendable (AVAudioPCMBuffer) -> Void)) throws -> AVAudioFormat
    func pause()
    func close()
}

/// The input of this device: the shared audio session on iOS, then `AVAudioEngine`.
final class EngineMicrophone: DictationMicrophone, @unchecked Sendable {
    private let engine = AVAudioEngine()
    var engineObject: AnyObject { engine }

    func open(_ activation: DictationActivation,
              tap: (AVAudioFormat) -> (@Sendable (AVAudioPCMBuffer) -> Void)) throws -> AVAudioFormat {
        #if os(iOS)
        let s = AVAudioSession.sharedInstance()
        if activation == .full {
            try s.setCategory(.playAndRecord, mode: .spokenAudio, options: [.duckOthers, .allowBluetoothHFP, .defaultToSpeaker])
        }
        if activation != .kept { try s.setActive(true, options: .notifyOthersOnDeactivation) }
        // Settings > Voice > Microphones: first connected one in the user's order
        if activation == .full { MicrophonePreference.apply(to: s) }
        #endif
        if engine.isRunning { engine.stop() }
        #if os(macOS)
        MacMicrophoneOrder.apply(to: engine) // Settings > Voice > Microphones: first connected one in the user's order
        #endif
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CloudSpeechError.unavailable(-1) }
        let receive = tap(format)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buf, _ in receive(buf) }
        engine.prepare()
        try engine.start()
        return format
    }

    func pause() { engine.pause() }

    func close() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
    }
}
