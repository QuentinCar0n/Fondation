import SwiftUI

/// Barre de lecture à voix haute (ReadAloudBar), au-dessus du composer pendant la lecture :
/// "Pause reading" / "Resume reading", "Stop reading", "Read-aloud speed", "Jump to current".
public struct ReadAloudBar: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var voice: VoiceController

    public init(voice: VoiceController) { self.voice = voice }

    private static let speeds: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    public var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "speaker.wave.2.fill")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(voice.isPaused ? "Paused" : "Reading aloud")
                .font(.system(size: 12, weight: .medium))
            Spacer(minLength: 8)
            Button { voice.jumpToCurrent() } label: {
                Label("Jump to current", systemImage: "arrow.down.to.line").font(.system(size: 11.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle(FondationPalette.workingBlue)
            .accessibilityLabel("Jump to current")
            Menu {
                ForEach(Self.speeds, id: \.self) { s in
                    Button { voice.setSpeed(s) } label: {
                        if s == voice.speed { Label(Self.label(s), systemImage: "checkmark") } else { Text(Self.label(s)) }
                    }
                }
            } label: {
                Text(Self.label(voice.speed)).font(.system(size: 11.5, design: .monospaced))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
            .help("Read-aloud speed")
            .accessibilityLabel("Read-aloud speed")
            iconButton(voice.isPaused ? "Resume reading" : "Pause reading", voice.isPaused ? "play.fill" : "pause.fill") {
                voice.isPaused ? voice.resume() : voice.pause()
            }
            iconButton("Stop reading", "stop.fill") { voice.stop() }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10).fill(scheme == .dark ? Color(white: 0.1) : Color(white: 0.97)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.1), lineWidth: 1))
    }

    static func label(_ s: Double) -> String {
        s == s.rounded() ? "\(Int(s))x" : "\(s.formatted(.number.precision(.fractionLength(0...2))))x"
    }

    private func iconButton(_ label: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 11)).frame(width: 22, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Bouton "Read aloud" d'un message : devient "Stop reading" / "Resume reading" pendant sa lecture,
/// "Cancel speech generation" avant le premier mot. Erreur : "Could not read aloud".
struct ReadAloudMessageButton: View {
    let text: String
    var mobile = false
    let action: () -> Void
    @State private var failed = false

    var body: some View {
        let v = VoiceController.active
        let mine = v?.currentText == text
        let label = mine ? (v?.preparing == true ? "Cancel speech generation" : v?.isPaused == true ? "Resume reading" : "Stop reading") : "Read aloud"
        Button {
            if mine, v?.isPaused == true { v?.resume(); return }
            let skip = UserDefaults.standard.object(forKey: "pref.readAloud.skipCode") as? Bool ?? true
            let spoken = skip ? VoiceController.withoutCodeBlocks(text) : text
            if !mine, v == nil || spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { failed = true; return }
            action()
        } label: {
            Image(systemName: mine ? (mobile ? (v?.isPaused == true ? "play.fill" : "stop.fill") : "speaker.wave.2.fill") : "speaker.wave.2")
                .font(.system(size: mobile ? 13 : 11.5))
                .frame(width: mobile ? TimelineMobileTarget.side : 22, height: mobile ? TimelineMobileTarget.side : 20)
                .contentShape(Rectangle())
                .padding(.vertical, mobile ? TimelineMobileTarget.inset : 0)
        }
        .buttonStyle(.plain)
        .foregroundStyle(mine ? Color.primary : (mobile ? Color.primary.opacity(0.35) : Color.secondary))
        .help(label)
        .accessibilityLabel(label)
        .alert("Could not read aloud", isPresented: $failed) { Button("OK", role: .cancel) {} } message: {
            Text("There is nothing to read in this reply.")
        }
    }
}
