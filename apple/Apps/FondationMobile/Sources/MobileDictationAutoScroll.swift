import SwiftUI
import UIKit

// Dictée (#20) : le texte dicté s'écrit dans le champ du composer, qui ne grandit que jusqu'à 6 lignes
// (8 sur iPad) puis défile. Le UITextView du TextField SwiftUI ne suit pas un texte posé par le code : les
// derniers mots restaient sous le bord. Pendant la dictée, le champ défile donc jusqu'en bas à chaque
// nouveau texte, avec une courte animation (aucune sous Réduire les animations).
// Si l'utilisateur remonte lui-même pour relire, le suivi s'arrête ; il reprend quand il revient en bas.

extension View {
    /// Suit la fin du texte du champ tant que `active` (dictée en cours) est vrai.
    func dictationAutoScroll(text: String, active: Bool) -> some View {
        background(MobileDictationAutoScroll(text: text, active: active).allowsHitTesting(false))
    }
}

/// Sonde invisible posée derrière le TextField : retrouve son UITextView et le fait défiler.
struct MobileDictationAutoScroll: UIViewRepresentable {
    let text: String
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.isUserInteractionEnabled = false
        v.isAccessibilityElement = false
        return v
    }

    func updateUIView(_ v: ProbeView, context: Context) {
        v.animated = !reduceMotion
        guard v.follows(active: active) else { return }
        // Après la mise en page du nouveau texte (taille du contenu à jour).
        DispatchQueue.main.async { v.followEnd() }
    }

    final class ProbeView: UIView {
        private(set) var active = false
        /// The final text replaces the last partial just after the take ends, often one line longer: the
        /// field still follows it for a moment (#20).
        private var finalTextUntil = Date.distantPast
        var animated = true
        /// L'utilisateur a remonté le texte : plus de suivi jusqu'au retour en bas.
        var paused = false
        private weak var textView: UITextView?
        private var observation: NSKeyValueObservation?

        /// A new text or a new state of the take: whether the end of the field is to be followed.
        func follows(active now: Bool) -> Bool {
            if now, !active { paused = false }
            if !now, active { finalTextUntil = Date().addingTimeInterval(0.6) }
            active = now
            return now || inFinalText
        }

        private var inFinalText: Bool { Date() < finalTextUntil }

        func followEnd() {
            guard active || inFinalText, let tv = resolveTextView() else { return }
            guard !paused, !tv.isDragging, !tv.isDecelerating else { return }
            tv.layoutIfNeeded()
            let bottom = Self.bottomOffset(tv)
            guard abs(tv.contentOffset.y - bottom) > 0.5 else { return }
            if animated {
                UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
                    tv.contentOffset.y = bottom
                }
            } else {
                tv.contentOffset.y = bottom
            }
        }

        static func bottomOffset(_ tv: UITextView) -> CGFloat {
            max(-tv.adjustedContentInset.top, tv.contentSize.height - tv.bounds.height + tv.adjustedContentInset.bottom)
        }

        /// UITextView du TextField voisin : le plus proche ancêtre commun qui en contient un sous la sonde.
        private func resolveTextView() -> UITextView? {
            if let tv = textView, tv.window != nil { return tv }
            guard let window else { return nil }
            let mine = convert(bounds, to: window)
            var ancestor = superview
            for _ in 0..<8 {
                guard let a = ancestor else { break }
                if let tv = Self.find(in: a, near: mine, window: window) {
                    attach(tv)
                    return tv
                }
                ancestor = a.superview
            }
            return nil
        }

        private static func find(in view: UIView, near frame: CGRect, window: UIWindow) -> UITextView? {
            for sub in view.subviews {
                if let tv = sub as? UITextView, tv.convert(tv.bounds, to: window).intersects(frame) { return tv }
                if let tv = find(in: sub, near: frame, window: window) { return tv }
            }
            return nil
        }

        private func attach(_ tv: UITextView) {
            textView = tv
            // Défilement par l'utilisateur : en pause s'il quitte le bas, reprise s'il y revient.
            observation = tv.observe(\.contentOffset, options: [.new]) { [weak self] tv, _ in
                MainActor.assumeIsolated {
                    guard let self, self.active, tv.isTracking || tv.isDragging || tv.isDecelerating else { return }
                    self.paused = tv.contentOffset.y < Self.bottomOffset(tv) - 4
                }
            }
        }
    }
}
