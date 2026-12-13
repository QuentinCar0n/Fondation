import SwiftUI

// [ios-screens] T3 iOS SecretTextInput.tsx + SecretRevealButton.tsx : champ secret avec bouton œil
// "Show secret" / "Hide secret" (eye / eye.slash). Utilisé par le mot de passe d'un fichier protégé
// (FilePasswordPrompt.tsx) et l'authentification HTTP du navigateur.

struct MobileScreensSecretField: View {
    let placeholder: String
    @Binding var text: String
    var accessibilityLabel: String?
    var onSubmit: () -> Void = {}
    @State private var revealed = false

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if revealed {
                    TextField(placeholder, text: $text)
                } else {
                    SecureField(placeholder, text: $text)
                }
            }
            .textContentType(.password)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityLabel(accessibilityLabel ?? placeholder)
            .onSubmit(onSubmit)
            Button { revealed.toggle() } label: {
                Image(systemName: revealed ? "eye.slash" : "eye")
                    .font(.system(size: 17)).foregroundStyle(T3M.muted)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(revealed ? "Hide secret" : "Show secret")
        }
    }
}
