import FondationKit
import SwiftUI

// T3 iOS ThreadHandoffSheet.tsx + useHandoffProject.tsx ("Continue on another machine").
// [threads-B] The linked machines a thread can move to (daemon thread_handoff.rs options): "Asking
// linked machines…", "This machine has no linked machines. Link one in Settings on desktop or web.",
// one row per machine (its reason under it when it cannot take the thread). Picking one starts the
// move and closes the sheet; the thread's own card (MobileThreadBHandoffCard) shows how it goes. A
// machine without a project of the same name asks for one ("Choose a project"), then "Move", or
// "Add project and move" (the other machine clones the repository first). Failure: the daemon's
// message, else "Could not move the thread.". "A message is still waiting to send from this device.
// Send or discard it first." while the thread has an unsent message on this device.

struct MobileThreadHandoffSheet: View {
    @Bindable var store: FondationStoreViewModel
    let thread: ThreadSummary
    @Environment(\.dismiss) private var dismiss
    @State private var options: [MobileThreadBMoveOption]?
    @State private var optionsError: String?
    @State private var picked: String?
    @State private var projectId: String?
    @State private var starting: String?
    @State private var error: String?

    /// T3 outbox: a message sent while offline waits on this device (MobileThreadB1Outbox.swift); a moved thread refuses it.
    private var outboxWaiting: Bool { MobileThreadOutbox.shared.has(thread.id) }
    private var chosen: MobileThreadBMoveOption? { options?.first { $0.environmentId == picked } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("The thread moves with its conversation and its code, including commits you have not pushed and uncommitted changes. This copy becomes read-only.")
                        .font(.system(size: 14)).foregroundStyle(T3M.muted).padding(.bottom, 8)
                    if outboxWaiting {
                        Text("A message is still waiting to send from this device. Send or discard it first.")
                            .font(.system(size: 14)).foregroundStyle(T3M.danger).padding(.top, 8)
                    }
                    if let options {
                        if options.isEmpty {
                            Text("This machine has no linked machines. Link one in Settings on desktop or web.")
                                .font(.system(size: 14)).foregroundStyle(T3M.muted).padding(.top, 16)
                        } else {
                            ForEach(options) { o in row(o) }
                        }
                    } else {
                        Text(optionsError ?? "Asking linked machines…").font(.system(size: 14)).foregroundStyle(T3M.muted).padding(.top, 16)
                    }
                    if let o = chosen, o.projectSelectionRequired {
                        if !o.projectChoices.isEmpty {
                            Text("Choose a project").font(.system(size: 13, weight: .medium)).foregroundStyle(T3M.muted)
                                .padding(.top, 16).padding(.bottom, 6)
                            VStack(spacing: 0) {
                                ForEach(o.projectChoices) { p in projectRow(p) }
                            }
                            .background(T3.hex(0x1F1F1F), in: RoundedRectangle(cornerRadius: 14))
                        }
                        Button { start(o.environmentId, projectId: projectId, addProject: projectId == nil) } label: {
                            Text(projectId == nil ? "Add project and move" : "Move")
                                .font(.system(size: 16, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 48)
                                .foregroundStyle(.black).background(T3M.fg, in: Capsule())
                        }
                        .buttonStyle(.plain).disabled(starting != nil || outboxWaiting).padding(.top, 16)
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
            .task {
                switch await MobileThreadBMoveModel.shared.options(store.baseURL, threadId: thread.id) {
                case .success(let o): options = o
                case .failure(let e): optionsError = e.message
                }
            }
        }
    }

    private func row(_ o: MobileThreadBMoveOption) -> some View {
        let disabled = (o.reason != nil && !o.projectSelectionRequired) || starting != nil || outboxWaiting
        return Button {
            if o.projectSelectionRequired { picked = o.environmentId; projectId = nil } else { start(o.environmentId, projectId: nil, addProject: false) }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(starting == o.environmentId ? "Moving to \(o.label)…" : o.label)
                    .font(.system(size: 16, weight: .bold)).foregroundStyle(T3M.fg)
                if let r = o.reason { Text(r).font(.system(size: 12)).foregroundStyle(T3M.muted) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 14).contentShape(Rectangle())
            .overlay(alignment: .bottom) { Rectangle().fill(T3M.border).frame(height: 1) }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .accessibilityAddTraits(picked == o.environmentId ? .isSelected : [])
    }

    private func projectRow(_ p: MobileThreadBMoveProject) -> some View {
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
        .disabled(starting != nil)
        .accessibilityAddTraits(projectId == p.id ? .isSelected : [])
    }

    private func start(_ env: String, projectId: String?, addProject: Bool) {
        starting = env
        error = nil
        var body: [String: Any] = ["environment_id": env, "add_project": addProject]
        if let projectId { body["project_id"] = projectId }
        Task {
            let err = await MobileThreadBMoveModel.shared.post(store.baseURL, "api/threads/\(thread.id)/handoff", body, fallback: "Could not move the thread.")
            starting = nil
            if let err { error = err; return }
            await MobileThreadBMoveModel.shared.refresh(store.baseURL, threadId: thread.id)
            dismiss()
        }
    }
}
