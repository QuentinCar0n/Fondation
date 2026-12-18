import Foundation
@preconcurrency import AVFoundation

/// The microphone order of Settings > Voice > Microphones on iOS: "Voice input uses the first
/// connected one in this list." Named microphones are ranked by the user (Move up / Move down);
/// "Other" stands for any wired or Bluetooth microphone without a rank, and a forgotten microphone
/// loses its rank and counts as Other again.
public enum MicrophonePreference {
    public static let orderKey = "fondation.mobile.micOrder"
    public static let forgottenKey = "fondation.mobile.forgottenMics"
    public static let other = "Other"
    static let separator: Character = "\u{1}"

    public struct Input: Equatable, Sendable {
        public let name: String
        public let builtIn: Bool
        public init(name: String, builtIn: Bool) { self.name = name; self.builtIn = builtIn }
    }

    public static func list(_ raw: String) -> [String] { raw.split(separator: separator).map(String.init) }
    public static func raw(_ list: [String]) -> String { list.joined(separator: String(separator)) }

    /// Name of the input to record from, or nil to leave the choice to the system (no order saved,
    /// or no ranked microphone connected).
    public static func pick(available: [Input], order: [String], forgotten: Set<String>) -> String? {
        guard !order.isEmpty else { return nil }
        let ranked = order.filter { $0 == other || !forgotten.contains($0) }
        let named = Set(ranked.filter { $0 != other })
        var withOther = ranked
        if !withOther.contains(other) { withOther.append(other) }
        for entry in withOther {
            if entry == other {
                if let any = available.first(where: { !$0.builtIn && !named.contains($0.name) }) { return any.name }
            } else if available.contains(where: { $0.name == entry }) {
                return entry
            }
        }
        return nil
    }

    #if os(iOS)
    /// Points the active session at the preferred microphone. Errors are ignored: the system input
    /// still records.
    public static func apply(to session: AVAudioSession, defaults: UserDefaults = .standard) {
        let ports = session.availableInputs ?? []
        let inputs = ports.map { Input(name: $0.portName, builtIn: $0.portType == .builtInMic) }
        guard let name = pick(available: inputs, order: list(defaults.string(forKey: orderKey) ?? ""),
                              forgotten: Set(list(defaults.string(forKey: forgottenKey) ?? ""))),
              let port = ports.first(where: { $0.portName == name }),
              session.preferredInput?.uid != port.uid else { return }
        try? session.setPreferredInput(port)
    }
    #endif
}
