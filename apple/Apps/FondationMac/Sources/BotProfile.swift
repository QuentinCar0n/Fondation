import AppKit
import FondationKit
import SwiftUI

// [bots] Pages of a bot's settings sheet on the Mac (BotSettingsSheet.swift): the scrolling page,
// grouped rows, Persona (name and persona) and Can use (allowed apps and folders). Monochrome.

/// A scrolling page of the settings sheet.
struct BotFormPage<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) { content() }
                .padding(.horizontal, 24).padding(.vertical, 20)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Rows

/// A rounded group of rows with thin dividers aligned on the text, as in System Settings. A solid
/// card of the data visual language (Wave 2): card fill and a 0.5 pt hairline, no translucency.
struct BotRowGroup<Content: View>: View {
    /// Where the dividers start: after a row icon (`BotSheetRow` with a glyph) or at the text.
    var dividerInset: CGFloat = 12
    @ViewBuilder var content: () -> Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content()) { subs in
                ForEach(Array(subs.enumerated()), id: \.offset) { i, sub in
                    sub
                    if i < subs.count - 1 {
                        Rectangle().fill(DataSurface.separator(scheme)).frame(height: 0.5).padding(.leading, dividerInset)
                    }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous).fill(DataSurface.card(scheme)))
        .overlay(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous).strokeBorder(DataSurface.hairline(scheme), lineWidth: 0.5))
        .clipShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
    }
}

// MARK: - Persona

/// The persona, saved a moment after you stop typing and when the page closes. No Save button.
/// The name is renamed on the sheet's first page; the face is the mascot.
struct BotEditPage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var persona = ""
    @State private var personaSave: Task<Void, Never>?

    var body: some View {
        BotFormPage {
            SSection("Persona") {
                SBlock {
                    STextArea(placeholder: "You are a careful assistant who…", text: $persona, height: 260, label: "Persona")
                }
            }
        }
        .task(id: bot.id) { persona = bot.persona }
        .onChange(of: persona) { _, _ in
            personaSave?.cancel()
            personaSave = Task {
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled { savePersona() }
            }
        }
        .onDisappear {
            personaSave?.cancel()
            savePersona()
        }
    }

    private func savePersona() {
        guard persona != bot.persona else { return }
        let id = bot.id
        let change = BotSettingsChange.persona(persona)
        Task { _ = await BotSettingsWriter.shared(for: id).apply(change, to: id, store: store) }
    }
}

// MARK: - Apps & folders

/// Allowed apps with their real name and icon (bundle ID below), allowed folders; a minus button
/// on hover removes one. Apps are added from the open apps, an Applications pick or a bundle ID;
/// folders from an open panel or a typed path.
struct BotAccessPage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var newApp = ""
    @State private var newFolder = ""
    @State private var openApps: [(id: String, name: String)] = []
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        BotFormPage {
            header("Apps")
            BotRowGroup {
                if bot.policy.allowedApps.isEmpty { empty("No apps yet") }
                ForEach(bot.policy.allowedApps, id: \.self) { id in
                    BotAccessRow(title: MacBotApps.name(id), subtitle: id,
                                 warning: MacBotApps.isInstalled(id) ? nil : "Not installed on this Mac") {
                        MacBotAppTile(bundleId: id, size: 28)
                    } remove: { apply(.removeApp(id)) }
                }
                addAppRow
            }
            .padding(.bottom, 22)
            header("Folders")
            BotRowGroup {
                if bot.policy.allowedFolders.isEmpty { empty("No folders yet") }
                ForEach(bot.policy.allowedFolders, id: \.self) { path in
                    BotAccessRow(title: Self.folderName(path), subtitle: path, warning: nil) {
                        Image(nsImage: Self.folderIcon(path))
                            .resizable().frame(width: 28, height: 28).accessibilityHidden(true)
                    } remove: { apply(.removeFolder(path)) }
                }
                addFolderRow
            }
        }
        .task(id: bot.id) { openApps = BotSettingsTab.runningApps() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            openApps = BotSettingsTab.runningApps()
        }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading).padding(.horizontal, 12)
    }

    private var addAppRow: some View {
        HStack(spacing: 7) {
            STextField(placeholder: "Bundle ID, like com.apple.Notes", text: $newApp, width: nil, height: 28) { addApp(newApp) }
                .accessibilityLabel("Bundle ID to allow")
            SSmallButton("Add", icon: "plus") { addApp(newApp) }
                .disabled(newApp.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel("Add app")
            Menu {
                let open = openApps.filter { !bot.policy.allowedApps.contains($0.id) }
                if open.isEmpty { Text("No other app is open") }
                ForEach(open, id: \.id) { app in
                    Button(app.name) { addApp(app.id) }
                }
                Divider()
                Button("Choose an App…") { chooseApp() }
            } label: {
                SDropdownLabel(text: "Add an open app", width: 180)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Add an open app")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var addFolderRow: some View {
        HStack(spacing: 7) {
            STextField(placeholder: "~/Documents/Invoices", text: $newFolder, width: nil, height: 28) { addFolder(newFolder) }
                .accessibilityLabel("Folder to allow")
            SSmallButton("Add", icon: "plus") { addFolder(newFolder) }
                .disabled(newFolder.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel("Add folder")
            SSmallButton("Choose…", icon: "folder") { chooseFolder() }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    /// The folder's own icon when it exists on this Mac, else the generic folder.
    static func folderIcon(_ path: String) -> NSImage {
        let key = BotSettingsTab.folderKey(path)
        var dir: ObjCBool = false
        if FileManager.default.fileExists(atPath: key, isDirectory: &dir), dir.boolValue {
            return NSWorkspace.shared.icon(forFile: key)
        }
        return NSWorkspace.shared.icon(for: .folder)
    }

    static func folderName(_ path: String) -> String {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? path
    }

    private func addApp(_ raw: String) {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        newApp = ""
        guard !bot.policy.allowedApps.contains(id) else { return }
        if NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) == nil {
            _ = ToastCenter.shared.show(.warning, "No app with this bundle ID is installed",
                                        description: "\(id) is allowed anyway, in case you install it later.")
        }
        apply(.addApp(id))
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.prompt = "Allow"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier { addApp(id) }
    }

    /// Adds a folder once: `~/X` and `/Users/<u>/X` are the same folder. The whole disk and the
    /// whole home folder are refused.
    private func addFolder(_ raw: String) {
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        let key = BotSettingsTab.folderKey(path)
        if BotSettingsTab.isTooBroad(key) {
            BotSettingsTab.toastError("Choose a folder inside your home folder", "A bot cannot be allowed the whole disk or your whole home folder.")
            return
        }
        newFolder = ""
        guard !bot.policy.allowedFolders.contains(where: { BotSettingsTab.folderKey($0) == key }) else { return }
        apply(.addFolder(path))
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Allow"
        panel.message = "Choose a folder inside your home folder."
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url { addFolder(url.path) }
    }

    private func apply(_ change: BotSettingsChange) {
        let id = bot.id
        Task { _ = await BotSettingsWriter.shared(for: id).apply(change, to: id, store: store) }
    }
}

/// An allowed app or folder: icon, name, bundle ID or path below, a remove button on hover.
struct BotAccessRow<Icon: View>: View {
    let title: String
    let subtitle: String
    let warning: String?
    @ViewBuilder var icon: () -> Icon
    let remove: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 12) {
            icon()
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13.5)).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
                HStack(spacing: 4) {
                    Text(subtitle).lineLimit(1).truncationMode(.middle)
                    if let warning { Text("· \(warning)") }
                }
                .font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
            }
            Spacer(minLength: 8)
            Button(action: remove) {
                Image(systemName: "minus.circle.fill").font(.system(size: 15))
                    .foregroundStyle(hover ? AnyShapeStyle(Color.red) : AnyShapeStyle(.tertiary))
            }
            .buttonStyle(.plain)
            .opacity(hover ? 1 : 0.5)
            .help("Remove \(title)")
            .accessibilityLabel("Remove \(title)")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(FStyle.fg(scheme).opacity(hover ? 0.035 : 0))
        .onHover { hover = $0 }
        .contextMenu { Button("Remove", role: .destructive, action: remove) }
        .accessibilityElement(children: .combine)
    }
}
