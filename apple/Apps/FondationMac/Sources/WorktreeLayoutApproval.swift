import FondationKit
import SwiftUI

/// "Let this project run its worktree commands?" : avant le premier thread en worktree d'un projet
/// qui a des scripts "Run automatically on worktree creation", l'utilisateur approuve ces commandes
/// (Approve and continue) ou bloque la création (Cancel : le message reste dans le composer).
/// L'approbation vaut pour ce jeu de commandes ; elle est enregistrée par projet, sauf avec
/// `FONDATION_EPHEMERAL_APPROVALS=1` (tests : mémoire seule).
@MainActor @Observable
final class WorktreeLayoutApproval {
    static let shared = WorktreeLayoutApproval()

    struct Request: Identifiable {
        let id = UUID()
        let projectTitle: String
        let commands: [String]
    }

    var pending: Request?
    /// The waiting `ensure` call. Resumed exactly once, by `answer(_:)`.
    @ObservationIgnored private var continuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var memory: [String: String] = [:]
    private var ephemeral: Bool { ProcessInfo.processInfo.environment["FONDATION_EPHEMERAL_APPROVALS"] == "1" }

    private static func key(_ projectId: String) -> String { "fondation.worktreeCommandsApproved.\(projectId)" }
    private static func signature(_ scripts: [ProjectScript]) -> String { scripts.map(\.command).joined(separator: "\n") }

    /// true si les commandes sont déjà approuvées ou si l'utilisateur les approuve maintenant.
    func isApproved(projectId: String, scripts: [ProjectScript]) -> Bool {
        (ephemeral ? memory[projectId] : UserDefaults.standard.string(forKey: Self.key(projectId))) == Self.signature(scripts)
    }

    func ensure(projectId: String, projectTitle: String, scripts: [ProjectScript]) async -> Bool {
        let sig = Self.signature(scripts)
        let saved = ephemeral ? memory[projectId] : UserDefaults.standard.string(forKey: Self.key(projectId))
        if saved == sig { return true }
        // A second worktree thread while the dialog waits: the first request is cancelled (its
        // message stays in the composer) instead of waiting forever behind the new dialog.
        answer(false)
        let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            continuation = c
            pending = Request(projectTitle: projectTitle, commands: scripts.map(\.command))
        }
        if ok {
            if ephemeral { memory[projectId] = sig } else { UserDefaults.standard.set(sig, forKey: Self.key(projectId)) }
        }
        return ok
    }

    /// Answers the shown request. Only the first answer counts: a double click, or Return and a
    /// click together, never resumes the continuation twice.
    func answer(_ ok: Bool) {
        guard let c = continuation else { return }
        continuation = nil
        pending = nil
        c.resume(returning: ok)
    }

    /// Lance les scripts dans le worktree du thread dès que le démon l'a lié (20 s au plus).
    static func runWhenReady(store: FondationStoreViewModel, threadId: String, scripts: [ProjectScript]) async {
        for _ in 0..<80 {
            if let path = store.shell?.activeThreads.first(where: { $0.id == threadId })?.worktreePath, !path.isEmpty {
                let tid = "term_wt_\(threadId)"
                await store.openTerminal(terminalId: tid, cwd: path)
                for s in scripts { await store.writeTerminal(terminalId: tid, input: s.command + "\r") }
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}

/// Dialogue (max-w-2xl) : titre, liste des commandes avec leur moment d'exécution, Cancel / Approve and continue.
struct WorktreeLayoutApprovalOverlay: View {
    @State private var model = WorktreeLayoutApproval.shared
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let r = model.pending {
            ZStack {
                Color.black.opacity(0.32).ignoresSafeArea()
                VStack(alignment: .leading, spacing: 14) {
                    Text("Let this project run its worktree commands?")
                        .textFont(16, weight: .semibold).foregroundStyle(FStyle.fg(scheme))
                    (Text(r.projectTitle).fontWeight(.medium).foregroundStyle(FStyle.fg(scheme))
                     + Text(" sets up worktree chats with its own commands from ")
                     + Text("project scripts").monospaced()
                     + Text(". They run on this environment's machine with your permissions, outside any agent sandbox. You are asked again whenever their text changes."))
                        .textFont(13).foregroundStyle(FStyle.fgMuted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(r.commands.enumerated()), id: \.offset) { _, cmd in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Runs when a worktree chat starts, and when its folder is restored")
                                    .textFont(12).foregroundStyle(FStyle.fgMuted(scheme))
                                Text(cmd).textFont(12.5, design: .monospaced).foregroundStyle(FStyle.fg(scheme))
                                    .textSelection(.enabled)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(FStyle.fg(scheme).opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    HStack(spacing: 8) {
                        Spacer()
                        Button("Cancel") { model.answer(false) }.keyboardShortcut(.cancelAction)
                        Button("Approve and continue") { model.answer(true) }.keyboardShortcut(.defaultAction)
                    }
                }
                .padding(20)
                .frame(maxWidth: 560)
                .background(FStyle.canvas(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(FStyle.border(scheme), lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 24, y: 8)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Let this project run its worktree commands?")
        }
    }
}
