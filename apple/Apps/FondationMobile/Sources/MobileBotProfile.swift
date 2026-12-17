import FondationKit
import SwiftUI

// [bots] Pages of a bot's settings on iPhone, pushed inside its settings sheet (MobileBotSheet.swift):
// Persona (name and persona, saved as you go) and Apps & folders ("Can use"). Design v4 removed
// the profile page that used to hold them.

/// 28 pt rounded-square icon of a settings row. Design v4: monochrome, whatever `tint` says.
struct MobileBotSettingsIcon: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(T3M.fg)
            .frame(width: 28, height: 28)
            .background(T3M.fg.opacity(0.1), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .accessibilityHidden(true)
    }
}

// MARK: - Edit

/// Name and persona, saved as you go: the name when the field is left, the persona a moment after
/// you stop typing and when the page closes. No Save button. The face is the mascot (design v4).
struct MobileBotEditPage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var name = ""
    @State private var persona = ""
    @State private var personaSave: Task<Void, Never>?
    @FocusState private var focus: Field?

    private enum Field: Hashable { case name, persona }

    var body: some View {
        MSPage(spacing: 18) {
            BotAvatar(bot: bot, size: 84)
                .frame(maxWidth: .infinity)
            MSSection("Name") {
                TextField("Name", text: $name)
                    .focused($focus, equals: .name)
                    .submitLabel(.done)
                    .onSubmit(saveName)
                    .font(MSType.body)
                    .padding(.horizontal, 16).frame(minHeight: 44)
                    .accessibilityLabel("Name")
            }
            MSSection("Persona") {
                TextEditor(text: $persona)
                    .focused($focus, equals: .persona)
                    .font(.system(size: 15))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 180)
                    .padding(10)
                    .accessibilityLabel("Persona")
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .task(id: bot.id) {
            name = bot.name
            persona = bot.persona
        }
        .onChange(of: focus) { old, _ in
            if old == .name { saveName() }
            if old == .persona { savePersona() }
        }
        .onChange(of: persona) { _, _ in
            personaSave?.cancel()
            personaSave = Task {
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled { savePersona() }
            }
        }
        .onDisappear {
            personaSave?.cancel()
            saveName()
            savePersona()
        }
    }

    private func saveName() {
        let v = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { name = bot.name; return }
        if v != bot.name { apply(.name(v)) }
    }

    private func savePersona() {
        if persona != bot.persona { apply(.persona(persona)) }
    }

    private func apply(_ change: BotSettingsChange) {
        let id = bot.id
        Task { _ = await MobileBotSettingsWriter.shared(for: id).apply(change, to: id, store: store) }
    }
}

// MARK: - Apps & folders

/// Allowed apps by name and icon (bundle ID below), allowed folders; swipe left to remove.
struct MobileBotAccessPage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var newApp = ""
    @State private var newFolder = ""
    @State private var choosingFolder = false
    @State private var macHome: String?
    /// Removed here, until the bot comes back without them.
    @State private var removed: Set<String> = []
    @FocusState private var focus: Field?

    private enum Field: Hashable { case app, folder }

    private var apps: [String] { bot.policy.allowedApps.filter { !removed.contains("app:" + $0) } }
    private var folders: [String] { bot.policy.allowedFolders.filter { !removed.contains("folder:" + $0) } }

    var body: some View {
        List {
            Section("Apps") {
                if apps.isEmpty {
                    Text("No apps yet").font(.system(size: 15)).foregroundStyle(T3M.muted)
                        .listRowBackground(T3M.groupedCard)
                }
                ForEach(apps, id: \.self) { id in
                    let app = MobileBotApp.from(bundleId: id)
                    HStack(spacing: 12) {
                        MobileBotAppTile(app: app, size: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(app.name).font(.system(size: 17)).foregroundStyle(T3M.fg).lineLimit(1)
                            Text(id).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(T3M.groupedCard)
                    .accessibilityElement(children: .combine)
                }
                .onDelete { idx in
                    let list = apps
                    for i in idx { remove("app:" + list[i], .removeApp(list[i])) }
                }
                addRow("Bundle ID, like com.apple.Notes", text: $newApp, field: .app, label: "Add app", add: addApp)
            }
            Section("Folders") {
                if folders.isEmpty {
                    Text("No folders yet").font(.system(size: 15)).foregroundStyle(T3M.muted)
                        .listRowBackground(T3M.groupedCard)
                }
                ForEach(folders, id: \.self) { path in
                    HStack(spacing: 12) {
                        MobileBotSettingsIcon(symbol: "folder.fill", tint: T3.hex(0x0A84FF))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Self.folderName(path)).font(.system(size: 17)).foregroundStyle(T3M.fg).lineLimit(1)
                            Text(path).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(T3M.groupedCard)
                    .accessibilityElement(children: .combine)
                }
                .onDelete { idx in
                    let list = folders
                    for i in idx { remove("folder:" + list[i], .removeFolder(list[i])) }
                }
                addRow("~/Documents/Invoices", text: $newFolder, field: .folder, label: "Add folder", add: addFolder)
                Button { choosingFolder = true } label: {
                    Label("Choose a folder on the Mac", systemImage: "folder.badge.plus")
                        .font(.system(size: 17)).foregroundStyle(T3M.primary)
                        .frame(minHeight: 44)
                }
                .listRowBackground(T3M.groupedCard)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 44)
        .scrollDismissesKeyboard(.interactively)
        .sheet(isPresented: $choosingFolder) {
            MobileBotFolderPicker(base: store.baseURL) { allowFolder($0) }
        }
        .task(id: bot.id) {
            if macHome == nil { macHome = await MobileAddProjectAPI.browse(store.baseURL, path: nil)?.home }
        }
        .onChange(of: bot.policy) { _, _ in removed = [] }
    }

    static func folderName(_ path: String) -> String {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? path
    }

    private func addRow(_ placeholder: String, text: Binding<String>, field: Field, label: String, add: @escaping () -> Void) -> some View {
        let empty = text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty
        return HStack(spacing: 8) {
            TextField(placeholder, text: text)
                .font(.system(size: 16))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: field)
                .submitLabel(.done)
                .onSubmit(add)
                .accessibilityLabel(field == .app ? "App bundle ID" : "Folder path")
            Button(action: add) {
                Image(systemName: "plus.circle.fill").font(.system(size: 22)).foregroundStyle(T3M.primary)
            }
            .buttonStyle(.plain)
            .disabled(empty)
            .opacity(empty ? 0.4 : 1)
            .accessibilityLabel(label)
        }
        .frame(minHeight: 44)
        .listRowBackground(T3M.groupedCard)
    }

    private func addApp() {
        let id = newApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        newApp = ""
        if !bot.policy.allowedApps.contains(id) { apply(.addApp(id)) }
    }

    private func addFolder() {
        let path = newFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        newFolder = ""
        allowFolder(path)
    }

    private func allowFolder(_ path: String) {
        let key = MobileBotSettingsTab.folderKey(path, home: macHome)
        if !bot.policy.allowedFolders.contains(where: { MobileBotSettingsTab.folderKey($0, home: macHome) == key }) { apply(.addFolder(path)) }
    }

    private func remove(_ key: String, _ change: BotSettingsChange) {
        removed.insert(key)
        let id = bot.id
        Task {
            if !(await MobileBotSettingsWriter.shared(for: id).apply(change, to: id, store: store)) { removed.remove(key) }
        }
    }

    private func apply(_ change: BotSettingsChange) {
        let id = bot.id
        Task { _ = await MobileBotSettingsWriter.shared(for: id).apply(change, to: id, store: store) }
    }
}
