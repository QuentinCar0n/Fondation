import Foundation
import SwiftUI
import Testing
@testable import FondationKit

/// Forme d'onde de la dictée : calcul pur, et captures des états (repos, écoute, transcription) dans
/// les 3 thèmes quand FONDATION_RENDER_DIR est posé.
@MainActor
struct DictationVoiceVisualsTests {
    @Test func silenceGivesFlatWave() {
        let t = DictationWaveMath.targets(levels: Array(repeating: 0, count: 32), bars: 7)
        #expect(t.count == 7)
        #expect(t.allSatisfy { $0 == 0 })
    }

    @Test func rightmostBarCarriesNewestLevelAndOlderOnesScrollLeft() {
        var levels = Array(repeating: Float(0), count: 32)
        levels[31] = 1
        var t = DictationWaveMath.targets(levels: levels, bars: 7)
        #expect(t[6] == 1)
        #expect(t[0..<6].allSatisfy { $0 == 0 })
        // At each new level the loud one moves one bar left. It never disappears on the way (#10).
        for place in (0..<6).reversed() {
            levels.append(0); levels.removeFirst()
            t = DictationWaveMath.targets(levels: levels, bars: 7)
            #expect(t.indices.filter { t[$0] == 1 } == [place])
        }
    }

    /// Reduce Motion: no bar moves sideways, and the height says if the microphone hears the voice (#10).
    @Test func theStillShapeFollowsTheVoice() {
        #expect(DictationWaveMath.still(levels: Array(repeating: 0, count: 32), bars: 7).allSatisfy { $0 == 0 })
        let quiet = DictationWaveMath.still(levels: Array(repeating: 0.1, count: 32), bars: 7)
        let loud = DictationWaveMath.still(levels: Array(repeating: 1, count: 32), bars: 7)
        #expect(zip(quiet, loud).allSatisfy { $0 < $1 })
        #expect(loud == loud.reversed() && loud.max() == 1)
        #expect(DictationWaveMath.still(levels: [1], bars: 0).isEmpty)
        #expect(DictationWaveMath.still(levels: [1], bars: 1) == [1])
    }

    @Test func equalLevelsGiveEqualBarsWithNoEnvelope() {
        let t = DictationWaveMath.targets(levels: Array(repeating: 0.5, count: 32), bars: 7)
        #expect(t.allSatisfy { abs($0 - t[0]) < 0.0001 })
    }

    /// The height says how loud the voice is, not only that there is one (#10).
    @Test func aMiddleLevelGivesAMiddleHeight() {
        let heights = [Float(0), 0.1, 0.25, 0.5, 0.75, 1].map { DictationWaveMath.targets(levels: [$0], bars: 1)[0] }
        #expect(zip(heights, heights.dropFirst()).allSatisfy { $0 < $1 })
        #expect(heights.first == 0 && heights.last == 1)
        #expect(heights[1] > 0.1, "a soft voice shows")
    }

    @Test func wideWaveUsesEverySample() {
        let levels = (0..<32).map { Float($0) / 31 }
        let t = DictationWaveMath.targets(levels: levels, bars: 29)
        #expect(t.count == 29)
        #expect(t.allSatisfy { $0 >= 0 && $0 <= 1 })
    }

    @Test func smoothingIsFrameRateIndependentAndBounded() {
        // Une seconde à 60 ou 120 Hz mène quasiment au même point.
        var a: CGFloat = 0, b: CGFloat = 0
        for _ in 0..<60 { a = DictationWaveMath.smooth(a, toward: 1, dt: 1.0 / 60) }
        for _ in 0..<120 { b = DictationWaveMath.smooth(b, toward: 1, dt: 1.0 / 120) }
        #expect(abs(a - b) < 0.001)
        #expect(a <= 1 && a > 0.99)
        // Attaque plus rapide que la relâche.
        let up = DictationWaveMath.smooth(0, toward: 1, dt: 1.0 / 60)
        let down = 1 - DictationWaveMath.smooth(1, toward: 0, dt: 1.0 / 60)
        #expect(up > down)
    }

    @Test func energyFollowsRecentLevels() {
        #expect(DictationWaveMath.energy(levels: []) == 0)
        #expect(DictationWaveMath.energy(levels: [0, 0, 0, 1, 1, 1, 1]) == 1)
    }

    @Test func voiceOverValues() {
        #expect(DictationVoiceState.listening.accessibilityValue == "Listening")
        #expect(DictationVoiceState.transcribing.accessibilityValue == "Transcribing")
        #expect(DictationVoiceState.paused.accessibilityValue == "Paused")
        #expect(DictationVoiceState.idle.accessibilityValue.isEmpty)
    }

    /// Pastille telle que le composer Mac la compose (✕, onde, fond), pour les preuves.
    private struct Pill: View {
        let state: DictationVoiceState
        let levels: [Float]
        let scheme: ColorScheme
        var body: some View {
            let active = state != .idle
            HStack(spacing: 0) {
                if active {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(FStyle.fgMuted(scheme))
                        .frame(width: 22, height: 28)
                }
                ZStack {
                    if active {
                        DictationVoiceGlyph(state: state, levels: { levels }, tint: FStyle.accent(scheme))
                    } else {
                        Image(systemName: "mic").font(.system(size: 14, weight: .medium)).foregroundStyle(FStyle.fgMuted(scheme))
                    }
                }
                .frame(width: active ? 44 : 28, height: 28)
            }
            .padding(.leading, active ? 3 : 0)
            .background { if active { DictationPillBackground(state: state, levels: { levels }, tint: FStyle.accent(scheme)) } }
        }
    }

    @Test func renderStates() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_DIR"] else { return }
        // Niveau simulé : une syllabe qui monte puis retombe.
        let speech: [Float] = (0..<32).map { i in Float(max(0.06, sin(Double(i) / 31 * .pi * 3.2) * 0.9)) }
        let quiet: [Float] = (0..<32).map { i in Float(0.05 + 0.15 * abs(sin(Double(i) * 0.7))) }
        for theme in FondationThemeID.allCases {
            FondationThemeStore.shared.theme = theme
            for dark in [true, false] {
                let scheme: ColorScheme = dark ? .dark : .light
                let rows: [(String, DictationVoiceState, [Float])] = [
                    ("Idle", .idle, []), ("Preparing", .preparing, []), ("Listening, quiet", .listening, quiet),
                    ("Listening, speaking", .listening, speech), ("Paused", .paused, []), ("Transcribing", .transcribing, []),
                    ("Reduce motion", .listening, speech),
                ]
                let view = VStack(alignment: .leading, spacing: 16) {
                    Text("\(theme.title) \u{00B7} \(dark ? "dark" : "light")")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(FStyle.textStrong(scheme))
                    ForEach(rows, id: \.0) { name, state, lv in
                        HStack(spacing: 16) {
                            Text(name).font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme)).frame(width: 130, alignment: .leading)
                            Spacer(minLength: 0)
                            Pill(state: state, levels: lv, scheme: scheme)
                                .environment(\.dictationStaticRendering, name == "Reduce motion")
                            Circle().fill(FStyle.sendFill(scheme)).frame(width: 28, height: 28)
                                .overlay(Image(systemName: "arrow.up").font(.system(size: 12, weight: .semibold)).foregroundStyle(FStyle.sendGlyph(scheme)))
                        }
                        .padding(.horizontal, 12).frame(height: 44)
                        .background(RoundedRectangle(cornerRadius: 14).fill(FStyle.newComposerBg(scheme)))
                        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(FStyle.newComposerBorder(scheme)))
                    }
                }
                .padding(24)
                .frame(width: 380)
                .background(FStyle.canvas(scheme))
                .environment(\.colorScheme, scheme)
                let r = ImageRenderer(content: view)
                r.scale = 2
                guard let img = r.cgImage else { continue }
                let url = URL(fileURLWithPath: dir).appendingPathComponent("mic-\(theme.rawValue)-\(dark ? "dark" : "light").png")
                let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
                CGImageDestinationAddImage(dest, img, nil)
                CGImageDestinationFinalize(dest)
            }
        }
        FondationThemeStore.shared.theme = .fondation
    }
}
