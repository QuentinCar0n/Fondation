import FondationSpeech
import SwiftUI

/// The connection to the engine is lost during a take (#18): one calm line in the composer, the same on the
/// iPhone, the iPad and the Mac. It stays until the connection has held for a few seconds
/// (`DictationSession.connectionMessage`), so nothing flashes.
public struct DictationConnectionLine: View {
    @Environment(\.colorScheme) private var scheme
    private let session: DictationSession

    public init(_ session: DictationSession) { self.session = session }

    public var body: some View {
        if let message = session.connectionMessage {
            HStack(spacing: 6) {
                Image(systemName: "wifi.exclamationmark").glyphFont(12)
                Text(Self.text).textFont(13).lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .foregroundStyle(FStyle.fgMuted(scheme))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(message)
            .transition(.opacity)
        }
    }

    /// Fits one line of an iPhone composer; VoiceOver reads the full sentence.
    static let text = "Connection unstable. Your audio is saved."
}
