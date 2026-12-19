import SwiftUI

// [threads-B2] Cartes de demande (T3 PendingApprovalCard.tsx, PendingUserInputCard.tsx) :
// - portée de la connexion (T3 `canOperateThread`) : sans orchestration:operate, les boutons sont grisés et la
//   carte dit « This connection cannot respond to approvals. » / « This connection cannot submit answers. » ;
// - texte d'approbation trop long (T3 approvalTextParts, 100 000 caractères) : début, phrase
//   « … N characters in the middle are not shown. The text ends with: » puis la fin (4 000 caractères).

private struct TimelineCanOperateThreadKey: EnvironmentKey {
    static let defaultValue = true
}

public extension EnvironmentValues {
    /// T3 useEnvironmentScope(AuthOrchestrationOperateScope) : la connexion peut agir sur le fil.
    var timelineCanOperateThread: Bool {
        get { self[TimelineCanOperateThreadKey.self] }
        set { self[TimelineCanOperateThreadKey.self] = newValue }
    }
}

public enum ApprovalTextCut {
    public static let length = 100_000
    public static let tailLength = 4_000

    /// (début, fin, caractères cachés) ; fin vide quand le texte tient en entier.
    public static func cut(_ text: String) -> (head: String, tail: String, hidden: Int) {
        let n = text.count
        guard n > length else { return (text, "", 0) }
        let head = String(text.prefix(length - tailLength))
        let tail = String(text.suffix(tailLength))
        return (head, tail, n - length)
    }

    /// T3 : plural one/other puis « The text ends with: ».
    public static func notice(hidden: Int) -> String {
        let count = hidden.formatted(.number)
        return hidden == 1
            ? "… \(count) character in the middle is not shown. The text ends with:"
            : "… \(count) characters in the middle are not shown. The text ends with:"
    }
}

/// Boîte plafonnée qui défile seule (ApprovalTextScroll) ; `fromEnd` ouvre sur la dernière ligne.
struct ApprovalTextScrollBox: View {
    let text: String
    var fromEnd = false
    let color: Color

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(text)
                    .font(.system(size: 14))
                    .lineSpacing(3)
                    .foregroundStyle(color)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(height: 1).id("end")
            }
            .frame(maxHeight: 160)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { if fromEnd { proxy.scrollTo("end", anchor: .bottom) } }
        }
    }
}

private struct TimelineCanReadHostFilesKey: EnvironmentKey {
    static let defaultValue = true
}

public extension EnvironmentValues {
    /// T3 useEnvironmentScope(AuthFilesystemReadScope) : la connexion peut lire les fichiers de la machine.
    var timelineCanReadHostFiles: Bool {
        get { self[TimelineCanReadHostFilesKey.self] }
        set { self[TimelineCanReadHostFilesKey.self] = newValue }
    }
}

private struct TimelineCommandOutputErrorKey: EnvironmentKey {
    static let defaultValue: @MainActor (String) -> String? = { _ in nil }
}

public extension EnvironmentValues {
    /// T3 thread-command-output : erreur de chargement de la sortie d'une commande (par commandId).
    var timelineCommandOutputError: @MainActor (String) -> String? {
        get { self[TimelineCommandOutputErrorKey.self] }
        set { self[TimelineCommandOutputErrorKey.self] = newValue }
    }
}
