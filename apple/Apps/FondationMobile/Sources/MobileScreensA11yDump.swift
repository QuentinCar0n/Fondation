import UIKit

/// [ios-screens] Réglage de test : `-FONDATION_A11Y_DUMP <secondes>` écrit l'arbre d'accessibilité vu par
/// VoiceOver (libellé, valeur, indice, traits) dans Documents/a11y-dump.txt du conteneur de l'app.
/// agent-device ne montre pas les indices (accessibilityHint) ; ce vidage les lit via UIAccessibility,
/// la même interface que VoiceOver. Rien n'est écrit sans le réglage.
enum MobileScreensA11yDump {
    @MainActor static func scheduleIfRequested() {
        #if !DEBUG
        return // Test probe: never in a Release build (audit OPS3).
        #endif
        let delay = UserDefaults.standard.double(forKey: "FONDATION_A11Y_DUMP")
        MobileScreensA11yPerform.scheduleIfRequested() // [ios-screens] actions nommées (Debug)
        // [ios-screens] Réglage de test : FONDATION_HIDDEN_TABS_SEED écrit une préférence "Navigation tabs" enregistrée
        // (domaine de l'app, modifiable ensuite par l'écran de réglages, contrairement à un argument de lancement).
        if let seed = UserDefaults.standard.string(forKey: "FONDATION_HIDDEN_TABS_SEED") {
            UserDefaults.standard.set(seed, forKey: "fondation.mobile.hiddenTabs")
        }
        guard delay > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { write() }
    }

    /// Premier élément d'accessibilité de libellé `label` (même parcours que VoiceOver).
    @MainActor static func find(_ label: String) -> NSObject? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for w in windows where !w.isHidden { if let hit = search(w, label, depth: 0) { return hit } }
        return nil
    }

    @MainActor private static func search(_ node: NSObject, _ label: String, depth: Int) -> NSObject? {
        guard depth < 60 else { return nil }
        if node.isAccessibilityElement && node.accessibilityLabel == label { return node }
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
        for c in children { if let hit = search(c, label, depth: depth + 1) { return hit } }
        return nil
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

/// [ios-screens] Réglage de test (Debug seulement) : `-FONDATION_A11Y_PERFORM "<libellé>|<action>,<action>|<délai>"`
/// déclenche les actions d'accessibilité nommées d'un élément comme VoiceOver (UIAccessibilityCustomAction),
/// une toutes les 3 s après le délai. XCUITest ne sait pas lancer une action nommée.
enum MobileScreensA11yPerform {
    @MainActor static func scheduleIfRequested() {
        #if DEBUG
        guard let spec = UserDefaults.standard.string(forKey: "FONDATION_A11Y_PERFORM") else { return }
        let parts = spec.split(separator: "|").map(String.init)
        guard parts.count >= 2 else { return }
        let delay = parts.count > 2 ? Double(parts[2]) ?? 6 : 6
        for (i, name) in parts[1].split(separator: ",").map(String.init).enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + Double(i) * 3) { perform(parts[0], name) }
        }
        #endif
    }

    @MainActor static func perform(_ label: String, _ name: String) {
        guard let el = MobileScreensA11yDump.find(label) else { log("missing element \(label)"); return }
        let actions = el.accessibilityCustomActions ?? []
        guard let action = actions.first(where: { $0.name == name }) else {
            log("missing action \(name) on \(label), actions=\(actions.map(\.name))")
            return
        }
        let before = el.accessibilityValue ?? ""
        if let handler = action.actionHandler {
            _ = handler(action)
        } else if let target = action.target as? NSObject {
            _ = target.perform(action.selector, with: action)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            log("\(name): \(before) -> \(MobileScreensA11yDump.find(label)?.accessibilityValue ?? "")")
        }
    }

    /// Journal Documents/a11y-perform.txt (lu par devicectl après le test).
    @MainActor private static func log(_ line: String) {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("a11y-perform.txt")
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (old + line + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
