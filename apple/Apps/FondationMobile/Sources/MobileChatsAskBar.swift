import FondationKit
import SwiftUI

// iPhone Chats root (navigation flow, 2026-12-19): an "Ask anything" composer docked at the bottom of
// the chats list, above the tab bar, as in the reference answer apps. It keeps the four composer
// controls (+, model, mic, send). Sending opens the new chat screen (MobileHomeScreen) with the text,
// which sends it through the one draft send path of MobileShellView; the thread then replaces that
// screen, so Back returns to the list. +, the model chip and the mic open the same controls there.

struct MobileChatsAskBar: View {
    @Bindable var store: FondationStoreViewModel
    /// The text and the project of the new chat; `action` says what the new chat screen does with it.
    let onAsk: (_ text: String, _ projectId: String?, _ action: MobileComposerInbox.Action) -> Void
    @State private var text = ""
    @State private var projectId: String? = MobileNewChat.projectId
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("fondation.mobile.model") private var selectedModelRaw = ""
    @AppStorage("fondation.mobile.effort") private var effort = "medium"
    @AppStorage("fondation.mobile.fastMode") private var fastModeOn = false
    @AppStorage(MobileModelPickerPrefs.chipLabel) private var chipLabelRaw = ""

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var projects: [Project] { (store.shell?.projects ?? []).filter { !$0.isNoProject } }

    private var projectName: String? {
        guard let projectId else { return nil }
        return projects.first { $0.id == projectId }?.name
    }

    /// The model the next new chat uses: the one picked last on this device, else the project's default.
    private var modelRaw: String {
        if !selectedModelRaw.isEmpty { return selectedModelRaw }
        let pid = store.shell?.projects.first { $0.id == projectId }?.defaultProviderInstanceId
        return (store.providers.first { $0.instanceId == pid } ?? store.providers.first)?.defaultModel ?? "claude"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Ask anything", text: $text, axis: .vertical)
                .lineLimit(1...5)
                .font(.scaled(17))
                .foregroundStyle(T3M.fg)
                .focused($focused)
                .submitLabel(.send)
                .onSubmit(send)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 4)
                .accessibilityIdentifier("fd.chats.ask.field")
            HStack(spacing: 0) {
                plusMenu
                modelChip
                // Large accessibility sizes: the project stays in the + menu, the row keeps its four controls.
                if let projectName, !typeSize.isAccessibilitySize {
                    Text(projectName)
                        .font(.scaled(13, weight: .medium))
                        .foregroundStyle(T3M.muted)
                        .lineLimit(1)
                        .frame(maxWidth: 112, alignment: .leading)
                        .padding(.leading, 4)
                        .accessibilityLabel("Project, \(projectName)")
                }
                Spacer(minLength: 4)
                micButton
                sendButton
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 4)
        }
        .mobileComposerGlass(RoundedRectangle(cornerRadius: 26, style: .continuous),
                             fallback: T3.newComposerBg(scheme), border: T3.newComposerBorder(scheme))
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .onChange(of: MobileNewChat.filterProjectId) { _, _ in projectId = MobileNewChat.projectId }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.chats.ask")
    }

    // MARK: Controls

    private var plusMenu: some View {
        Menu {
            Button { open(.attach) } label: { Label("Photos & files", systemImage: "paperclip") }
            if !projects.isEmpty {
                Picker(selection: Binding(get: { projectId ?? "" }, set: { pick($0.isEmpty ? nil : $0) })) {
                    Text("No project").tag("")
                    ForEach(projects) { p in Text(p.name).tag(p.id) }
                } label: { Label("Project", systemImage: "folder") }
                .pickerStyle(.menu)
            }
        } label: {
            Image(systemName: "plus")
                .font(.scaled(18, weight: .regular))
                .foregroundStyle(T3M.fg)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .accessibilityLabel("Add")
        .accessibilityHint("Attach files or choose the project of the new chat.")
        .accessibilityIdentifier("fd.chats.ask.plus")
    }

    private var modelChip: some View {
        let label = MobileModelPickerPrefs.resolvedChipLabel(chipLabelRaw)
        return Button { open(.model) } label: {
            MobileComposerModelChip(option: MobileModelOption.merged(store.providers).first { $0.id == modelRaw },
                                    fallback: modelRaw, effort: effort, fast: fastModeOn,
                                    showsDetail: false, iconOnly: label == "icon")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Model")
        .accessibilityIdentifier("fd.chats.ask.model")
    }

    private var micButton: some View {
        Button { open(.dictate) } label: {
            Image(systemName: "mic")
                .font(.scaled(17, weight: .regular))
                .foregroundStyle(T3M.fg)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dictate")
        .accessibilityIdentifier("fd.chats.ask.mic")
    }

    private var sendButton: some View {
        Button(action: send) {
            Image(systemName: "arrow.up")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(trimmed.isEmpty ? T3M.muted : T3M.onPrimary)
                .frame(width: 36, height: 36)
                .background(trimmed.isEmpty ? T3M.fg.opacity(0.08) : T3M.primary, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(trimmed.isEmpty)
        .animation(MobileMotion.snappy, value: trimmed.isEmpty)
        .accessibilityLabel("Send message")
        .accessibilityIdentifier("fd.chats.ask.send")
    }

    // MARK: Actions

    private func pick(_ pid: String?) {
        projectId = pid
        MobileLaunchRoute.recordProject(pid)
    }

    private func send() {
        guard !trimmed.isEmpty else { return }
        let words = trimmed
        text = ""
        focused = false
        onAsk(words, projectId, .send)
    }

    /// +, model and mic: the new chat screen opens with what was typed and that control.
    private func open(_ action: MobileComposerInbox.Action) {
        let words = trimmed
        text = ""
        focused = false
        onAsk(words, projectId, action)
    }
}
