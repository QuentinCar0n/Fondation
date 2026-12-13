import UIKit

/// [ios-screens] Réglage de test : `-FONDATION_A11Y_DUMP <secondes>` écrit l'arbre d'accessibilité vu par
/// VoiceOver (libellé, valeur, indice, traits) dans Documents/a11y-dump.txt du conteneur de l'app.
/// agent-device ne montre pas les indices (accessibilityHint) ; ce vidage les lit via UIAccessibility,
/// la même interface que VoiceOver. Rien n'est écrit sans le réglage.
enum MobileScreensA11yDump {
    @MainActor static func scheduleIfRequested() {
        let delay = UserDefaults.standard.double(forKey: "FONDATION_A11Y_DUMP")
        guard delay > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { write() }
    }

    @MainActor static func write() {
        var lines: [String] = []
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for w in windows where !w.isHidden { walk(w, depth: 0, into: &lines) }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("a11y-dump.txt")
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    @MainActor private static func walk(_ node: NSObject, depth: Int, into lines: inout [String]) {
        guard depth < 60 else { return }
        if node.isAccessibilityElement {
            var parts = ["label=\(node.accessibilityLabel ?? "")"]
            if let v = node.accessibilityValue, !v.isEmpty { parts.append("value=\(v)") }
            if let h = node.accessibilityHint, !h.isEmpty { parts.append("hint=\(h)") }
            if node.accessibilityTraits.contains(.button) { parts.append("button") }
            lines.append(String(repeating: " ", count: min(depth, 30)) + parts.joined(separator: " | "))
        }
        var children: [NSObject] = []
        if let els = node.accessibilityElements as? [NSObject], !els.isEmpty {
            children = els
        } else if node.accessibilityElementCount() != NSNotFound, node.accessibilityElementCount() > 0 {
            for i in 0..<node.accessibilityElementCount() {
                if let e = node.accessibilityElement(at: i) as? NSObject { children.append(e) }
            }
        } else if let v = node as? UIView {
            children = v.subviews
        }
        for c in children { walk(c, depth: depth + 1, into: &lines) }
    }
}
