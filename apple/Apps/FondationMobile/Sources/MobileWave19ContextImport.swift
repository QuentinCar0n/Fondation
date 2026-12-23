import FondationKit
import SwiftUI

// [wave19] ComposerEditor.tsx : pendant l'import d'un contexte collé (pièces jointes relues sur la machine),
// le composer montre « Copying context… » sous le champ. Réglage de test : FONDATION_CONTEXT_SLOW (secondes)
// allonge l'import pour la preuve robot.

@MainActor @Observable
final class MobileWave19ContextImport {
    static let shared = MobileWave19ContextImport()
    private(set) var importing = 0

    func during<T>(_ work: () async -> T) async -> T {
        importing += 1
        defer { importing -= 1 }
        if let s = UserDefaults.standard.string(forKey: "FONDATION_CONTEXT_SLOW"), let n = Double(s) {
            try? await Task.sleep(for: .seconds(n))
        }
        return await work()
    }
}

struct MobileWave19ContextImportNotice: View {
    @State private var state = MobileWave19ContextImport.shared

    var body: some View {
        if state.importing > 0 {
            Text("Copying context…")
                .textFont(12)
                .foregroundStyle(MStyle.muted)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
