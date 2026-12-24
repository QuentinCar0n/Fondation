import FondationKit
import SwiftUI

// Page « Agents » (ancienne carte « Customize ») : AI providers et Memory (icônes pleines colorées,
// valeur à droite), Permissions, puis les connecteurs (MobileConnectorRow, agent des connecteurs) et
// Location à part. Skills, MCP servers, Widgets et Chat defaults : mode avancé.

struct MobileCustomizeScreen: View {
    @Bindable var store: FondationStoreViewModel
    @State private var skillCount: Int?
    @UIModeSetting private var uiMode

    private static let connectorGroup: [MobileConnectorKind] = MobileConnectorKind.allCases.filter { $0 != .location }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Section 4 Agents (plan, 3.3) : Accounts, Permissions, Connectors, Memory en mode simple.
                MSSection {
                    link("Accounts", symbol: "cpu.fill", color: FStyle.hex(0xD97757),
                         value: store.providers.isEmpty ? nil : "\(store.providers.count) added", enabled: store.isConnected) {
                        MobileSettingsPage(store: store, title: "Providers")
                    }
                    MSSeparator(inset: MSMetrics.hig.appIconTextInset)
                    // Fondation : sauvegarde des conversations et mémoire des agents (MobileSettingsMemory.swift).
                    link("Memory", symbol: "brain.head.profile.fill", color: FStyle.hex(0x8E6CF0),
                         value: CentralMemoryModel.shared.rowValue, enabled: store.isConnected) {
                        MobileMemorySettings(store: store)
                    }
                    if uiMode == .advanced {
                        MSSeparator(inset: MSMetrics.hig.appIconTextInset)
                        link("Skills", symbol: "wand.and.sparkles", color: FStyle.hex(0x3B82F6), value: skillCount.map { "\($0)" }) {
                            MobileSkillsPage(store: store)
                        }
                        MSSeparator(inset: MSMetrics.hig.appIconTextInset)
                        link("MCP servers", symbol: "server.rack", color: FStyle.hex(0x30B05A),
                             value: "\(store.mcpServers.count) added") {
                            MobileMcpServersPage(store: store)
                        }
                        MSSeparator(inset: MSMetrics.hig.appIconTextInset)
                        // Widgets the user made ("Make your own widgets", MobileCustomWidgets.swift).
                        link("Widgets", symbol: "square.grid.2x2.fill", color: FStyle.hex(0x0A84FF),
                             value: CustomWidgetsModel.shared.widgets.isEmpty ? nil : "\(CustomWidgetsModel.shared.widgets.count)") {
                            MobileMyWidgetsScreen(store: store)
                        }
                        MSSeparator(inset: MSMetrics.hig.appIconTextInset)
                        link("Chat defaults", symbol: "text.bubble.fill", color: FStyle.hex(0x8E8E93), value: nil, enabled: store.isConnected) {
                            MobileSettingsPage(store: store, title: "Threads")
                        }
                    }
                }
                MSPermissionsSection(store: store)
                MSSection {
                    ForEach(Array(Self.connectorGroup.enumerated()), id: \.element) { i, k in
                        if i > 0 { MSSeparator(inset: MSMetrics.hig.appIconTextInset) }
                        MobileConnectorRow(kind: k)
                    }
                }
                MSSection { MobileConnectorRow(kind: .location) }
                NavigationLink { MobileConnectorsScreen(store: store).modifier(MobileHidesDock()) } label: {
                    Text("All connectors").textFont(15, weight: .medium).foregroundStyle(MStyle.primary)
                        .padding(.horizontal, MSMetrics.hig.textInset)
                        .frame(minHeight: MSMetrics.hig.minRow)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 40)
        }
        .msPageInfo()
        .scrollIndicators(.hidden)
        .background(MStyle.screen.ignoresSafeArea())
        .modifier(MobileGlassNavBar())
        .modifier(MSSoftTopEdge())
        .task(id: store.baseURL) { await CentralMemoryModel.shared.loadSummary(store.baseURL) }
        .task {
            await store.refreshProviders()
            await store.refreshAdminData()
            skillCount = await store.fetchComposerCatalog(projectId: nil).skills.count
        }
    }

    private func link<D: View>(_ title: String, symbol: String, color: Color, value: String?, enabled: Bool = true,
                               @ViewBuilder destination: @escaping () -> D) -> some View {
        NavigationLink { destination().modifier(MobileHidesDock()) } label: {
            HStack(spacing: MSMetrics.iconGap) {
                MSAppIcon(symbol: symbol, color: color)
                TextStack(spacing: 4) {
                    Text(title).textFont(17).foregroundStyle(MStyle.fg)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let v = value ?? (enabled ? nil : MSOffline.label) { Text(v).textFont(FStyle.status(16)).foregroundStyle(MStyle.muted).lineLimit(1) }
                }
                MSChevron()
            }
            .padding(.horizontal, MSMetrics.hig.hPad)
            .textRow(height: MSMetrics.iconRow)
            .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, value ?? (enabled ? nil : MSOffline.label)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
    }
}

/// Skills installées (catalogue du démon, lecture seule).
struct MobileSkillsPage: View {
    @Bindable var store: FondationStoreViewModel
    @State private var skills: [ComposerCatalogEntry]?
    var body: some View {
        MSPage(spacing: 14) {
            if let skills {
                if skills.isEmpty {
                    MSNote("No skills found. Add a SKILL.md under ~/.claude/skills.")
                } else {
                    ForEach(["personal", "project"], id: \.self) { scope in
                        let list = skills.filter { $0.scope == scope }
                        if !list.isEmpty {
                            MSSection(scope == "personal" ? "Personal" : "Project") {
                                ForEach(Array(list.enumerated()), id: \.element.id) { i, s in
                                    if i > 0 { MSSeparator(icon: true) }
                                    MSRowLayout(icon: "wand.and.stars", label: s.name)
                                        .accessibilityElement(children: .combine)
                                        .accessibilityHint(s.description)
                                }
                            }
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            }
        }
        .navigationTitle("Skills")
        .navigationBarTitleDisplayMode(.inline)
        .task { skills = await store.fetchComposerCatalog(projectId: nil).skills }
    }
}

/// Serveurs MCP du démon (lecture seule ; l'édition reste sur le Mac).
struct MobileMcpServersPage: View {
    @Bindable var store: FondationStoreViewModel
    var body: some View {
        MSPage(spacing: 14) {
            if store.mcpServers.isEmpty {
                MSNote("No MCP servers. Add them in Fondation on your Mac.")
            } else {
                MSSection {
                    ForEach(Array(store.mcpServers.enumerated()), id: \.element.id) { i, m in
                        if i > 0 { MSSeparator(icon: true) }
                        MSRowLayout(icon: m.transport == "stdio" ? "terminal" : "globe", label: m.name,
                                    description: m.commandOrUrl, detail: m.enabled ? "On" : "Off")
                    }
                }
            }
        }
        .navigationTitle("MCP servers")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.refreshAdminData() }
    }
}
