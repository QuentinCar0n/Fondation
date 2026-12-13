import FondationKit
import SwiftUI

// T3 iOS ThreadHandoffSheet.tsx + useHandoffProject.tsx ("Continue on another machine") :
// texte d'avertissement, liste des machines, puis "Choose a project" ; un projet choisi donne "Move",
// sinon "Add project and move" ouvre l'ajout de projet en mode passation (AddProjectScreen handoff,
// MobileScreensAddProject.swift : clone puis déplacement du fil). Échec : "Could not move the thread.".
// Fondation : la machine proposée est l'environnement du démon courant.

struct MobileThreadHandoffSheet: View {
    @Bindable var store: FondationStoreViewModel
    let thread: ThreadSummary
    @Environment(\.dismiss) private var dismiss
    @State private var picked = false
    @State private var projectId: String?
    @State private var moving = false
    @State private var error: String?

    private var machine: String { store.shell?.environment.name ?? "This machine" }
    private var candidates: [Project] { (store.shell?.projects ?? []).filter { $0.id != thread.projectId } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("The thread moves with its conversation and its code, including commits you have not pushed and uncommitted changes. This copy becomes read-only.")
                        .font(.system(size: 14)).foregroundStyle(T3M.muted).padding(.bottom, 8)
                    Button { picked = true } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(moving ? "Moving to \(machine)…" : machine).font(.system(size: 16, weight: .bold)).foregroundStyle(T3M.fg)
                            Text("Choose a project on this machine").font(.system(size: 12)).foregroundStyle(T3M.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 14).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(moving)
                    .accessibilityAddTraits(picked ? .isSelected : [])
                    Divider()
                    if picked {
                        if !candidates.isEmpty {
                            Text("Choose a project").font(.system(size: 13, weight: .medium)).foregroundStyle(T3M.muted)
                                .padding(.top, 16).padding(.bottom, 6)
                            VStack(spacing: 0) {
                                ForEach(candidates) { p in
                                    Button { projectId = projectId == p.id ? nil : p.id } label: {
                                        HStack {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(p.name).foregroundStyle(T3M.fg)
                                                Text(p.rootPath).font(.system(size: 11)).foregroundStyle(T3M.muted).lineLimit(1).truncationMode(.middle)
                                            }
                                            Spacer()
                                            if projectId == p.id { Image(systemName: "checkmark").foregroundStyle(T3M.primary) }
                                        }
                                        .padding(.vertical, 10).padding(.horizontal, 12).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(moving)
                                    .accessibilityAddTraits(projectId == p.id ? .isSelected : [])
                                }
                            }
                            .background(T3.hex(0x1F1F1F), in: RoundedRectangle(cornerRadius: 14))
                        }
                        Button { primary() } label: {
                            Text(projectId == nil ? "Add project and move" : "Move")
                                .font(.system(size: 16, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 48)
                                .foregroundStyle(.black).background(T3M.fg, in: Capsule())
                        }
                        .buttonStyle(.plain).disabled(moving).padding(.top, 16)
                    }
                    if let error {
                        Text(error).font(.system(size: 14)).foregroundStyle(T3M.danger).padding(.top, 12)
                            .accessibilityAddTraits(.isStaticText)
                    }
                }
                .padding(.horizontal, 20).padding(.top, 12)
            }
            .navigationTitle("Continue on another machine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }

    private func primary() {
        guard let pid = projectId else {
            // useHandoffProject.clone : ajout de projet en mode passation (clone puis déplacement).
            dismiss()
            let tid = thread.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { MobileScreens.push(.addProjectMove(threadId: tid)) }
            return
        }
        moving = true
        error = nil
        Task {
            if let err = await MobileScreensThreadMove.move(store.baseURL, threadId: thread.id, projectId: pid) {
                error = err.isEmpty ? "Could not move the thread." : err
                moving = false
                return
            }
            await store.refreshShell()
            moving = false
            dismiss()
        }
    }
}
