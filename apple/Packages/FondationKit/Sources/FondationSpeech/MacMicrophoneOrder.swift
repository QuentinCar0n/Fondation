import Foundation
@preconcurrency import AVFoundation
#if os(macOS)
import AudioToolbox
import CoreAudio
#endif

/// Settings > Voice > Microphones on the Mac: an ordered list of capture device ids
/// (`AVCaptureDevice.uniqueID`, the Core Audio device UID) plus "system" for the system default.
/// Dictation records from the first entry that is connected; "system", an empty list or no
/// connected entry leaves the system input.
public enum MacMicrophoneOrder {
    public static let key = "pref.voice.micOrder"
    public static let system = "system"

    /// UID of the input to record from, or nil for the system input.
    public static func pick(order: [String], connected: Set<String>) -> String? {
        for id in order {
            if id == system { return nil }
            if connected.contains(id) { return id }
        }
        return nil
    }

    static func savedOrder(_ defaults: UserDefaults = .standard) -> [String] {
        guard let raw = defaults.string(forKey: key), let data = raw.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    #if os(macOS)
    /// Points the engine's input at the preferred microphone. Leaves it unchanged when the system
    /// input applies or the device cannot be found.
    static func apply(to engine: AVAudioEngine) {
        let order = savedOrder()
        guard !order.isEmpty else { return }
        let session = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        guard let uid = pick(order: order, connected: Set(session.devices.map(\.uniqueID))),
              var device = deviceId(uid: uid),
              let unit = engine.inputNode.audioUnit else { return }
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                             &device, UInt32(MemoryLayout<AudioDeviceID>.size))
    }

    private static func deviceId(uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { ptr in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), ptr, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }
    #endif
}
