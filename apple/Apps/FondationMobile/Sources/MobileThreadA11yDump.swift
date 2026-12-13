import UIKit

/// Test hook for proof runs: with `-FONDATION_A11Y_HINT_DUMP 1`, writes the label and hint of every
/// accessibility element on screen to `Documents/a11y-hints.txt` every 2 s. UI test tools read labels and
/// values but not hints (`accessibilityHint`), which T3 parity rows such as the "Worked for" fold need.
@MainActor
enum MobileThreadA11yDump {
    static func startIfRequested() {
        guard UserDefaults.standard.string(forKey: "FONDATION_A11Y_HINT_DUMP") == "1" else { return }
        Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                write()
            }
        }
    }

    private static func write() {
        var lines: [String] = []
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for window in ws.windows { walk(window, depth: 0, into: &lines) }
        }
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        try? lines.joined(separator: "\n").write(to: dir.appendingPathComponent("a11y-hints.txt"), atomically: true, encoding: .utf8)
    }

    private static func walk(_ obj: NSObject, depth: Int, into lines: inout [String]) {
        guard depth < 60 else { return }
        if obj.isAccessibilityElement, let hint = obj.accessibilityHint, !hint.isEmpty {
            lines.append("\(obj.accessibilityLabel ?? "") | hint: \(hint) | value: \(obj.accessibilityValue ?? "")")
        }
        var children: [NSObject] = []
        if let els = obj.accessibilityElements as? [NSObject] { children += els }
        let n = obj.accessibilityElementCount()
        if n != NSNotFound, n > 0 {
            for i in 0..<n { if let e = obj.accessibilityElement(at: i) as? NSObject { children.append(e) } }
        }
        if let v = obj as? UIView { children += v.subviews }
        var seen = Set<ObjectIdentifier>()
        for c in children where seen.insert(ObjectIdentifier(c)).inserted { walk(c, depth: depth + 1, into: &lines) }
    }
}
