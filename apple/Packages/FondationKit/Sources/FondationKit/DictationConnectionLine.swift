import FondationSpeech
import SwiftUI

/// The connection to the engine is lost, no engine can be used, or the audio can't be saved (#18): one calm line in the
/// composer, the same on the iPhone, the iPad and the Mac. It says so during a take, and stays after Stop while the audio
/// waits for the connection (`DictationAfterStop`). VoiceOver reads the full sentence.
public struct DictationConnectionLine: View {
    @Environment(\.colorScheme) private var scheme
    private let trouble: DictationTrouble?

    public init(_ trouble: DictationTrouble?) { self.trouble = trouble }

    public var body: some View {
        if let trouble {
            HStack(spacing: 6) {
                Image(systemName: trouble.symbol).glyphFont(12)
                Text(trouble.line).textFont(13).lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .foregroundStyle(FStyle.fgMuted(scheme))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(trouble.message)
            .transition(.opacity)
        }
    }
}
