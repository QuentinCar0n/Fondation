import FondationKit
import FondationWidgetCore
import SwiftUI
import UIKit
import WidgetKit

// "Make your own widgets" (beta), modeled on the Claude iOS app: an onboarding sheet (Beta badge, collage
// of sample widgets, three rows, "Browse templates" / "Not now"), the templates gallery, and "My widgets".
// Widgets live in the daemon (/api/widgets, crates/fondation-remote/src/widgets); agents make them with the
// `fondation-widgets` MCP tools. This model mirrors the list into the App Group for the widget extension.

@Observable @MainActor
final class CustomWidgetsModel {
    static let shared = CustomWidgetsModel()

    var widgets: [CustomWidget] = CustomWidgetStore.read()
    var templates: [CustomWidgetTemplate] = CustomWidgetStore.readTemplates()
    var loading = false
    var error: String?
    var busyTemplate: String?
    private(set) var baseURL: URL?
    private var version: UInt64?
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(forName: CustomWidgetNotifications.changed, object: nil, queue: .main) { n in
            guard let w = n.object as? CustomWidget else { return }
            MainActor.assumeIsolated { CustomWidgetsModel.shared.replace(w) }
        }
    }

    private var client: CustomWidgetClient? { baseURL.map(CustomWidgetClient.init(baseURL:)) }

    func replace(_ w: CustomWidget) {
        if let i = widgets.firstIndex(where: { $0.id == w.id }) { widgets[i] = w } else { widgets.append(w) }
        publish()
    }

    private func publish() {
        if CustomWidgetStore.write(widgets) { WidgetCenter.shared.reloadTimelines(ofKind: CustomWidgetStore.kind) }
    }

    /// Lists widgets (and templates once); writes the App Group cache when something changed.
    func load(_ base: URL, templates withTemplates: Bool = false) async {
        if baseURL != base { version = nil }
        baseURL = base
        CustomWidgetStore.daemonURL = base
        guard let client else { return }
        loading = widgets.isEmpty
        defer { loading = false }
        do {
            let list = try await client.list()
            if list.version != version || list.widgets != widgets {
                version = list.version
                widgets = list.widgets
                publish()
            }
            error = nil
        } catch {
            self.error = FondationErrorText.describe(error)
        }
        if withTemplates || templates.isEmpty, let t = try? await client.templates() {
            templates = t
            CustomWidgetStore.writeTemplates(t)
        }
    }

    func install(_ t: CustomWidgetTemplate) async -> CustomWidget? {
        guard let client else { error = "Connect to your Mac first."; return nil }
        busyTemplate = t.id
        defer { busyTemplate = nil }
        do {
            let w = try await client.install(template: t.id)
            replace(w)
            return w
        } catch {
            self.error = FondationErrorText.describe(error)
            return nil
        }
    }

    func delete(_ w: CustomWidget) async {
        widgets.removeAll { $0.id == w.id }
        publish()
        try? await client?.delete(widget: w.id)
    }

    func refresh(_ w: CustomWidget) async {
        if let fresh = try? await client?.refresh(widget: w.id) { replace(fresh) }
    }
}

// MARK: - Onboarding

/// Claude's "Beta: Make your own widgets" sheet. Layout, top to bottom: the collage (inset under the grabber,
/// about 38 percent of the sheet), the Beta badge, title, subtitle and three rows, then the two buttons pinned
/// at the bottom. The compact detent is sized from the measured text so everything shows without scrolling;
/// when it cannot (very large Dynamic Type, small phones), the middle scrolls under a soft fade.
struct MobileWidgetsOnboardingSheet: View {
    var onBrowse: () -> Void
    var onDismiss: () -> Void
    @State private var model = CustomWidgetsModel.shared
    @State private var detailsHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @State private var bottomInset: CGFloat = 0
    @State private var expanded = false
    @ScaledMetric(relativeTo: .callout) private var iconWidth: CGFloat = 24

    /// Share of the sheet taken by the hero collage, and its bounds.
    private static let heroShare: CGFloat = 0.38
    private static let heroRange: ClosedRange<CGFloat> = 150...340
    /// Space above the collage so the grabber sits on the sheet, not on the widgets.
    private static let heroTopInset: CGFloat = 18
    private static let fadeHeight: CGFloat = 20
    private static let fallbackHeight: CGFloat = 560

    var body: some View {
        GeometryReader { geo in
            // About 38 percent of the sheet; less when the detent hit its cap, so the text fits before it scrolls.
            let room = geo.size.height + bottomInset - detailsHeight - footerHeight
            let share = geo.size.height * Self.heroShare
            let heroHeight = min(max(detailsHeight > 0 ? min(share, room) : share, Self.heroRange.lowerBound),
                                 Self.heroRange.upperBound)
            VStack(spacing: 0) {
                hero.frame(height: heroHeight)
                ScrollView {
                    details
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailsHeight = $0 }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .mask(VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fadeHeight)
                })
                footer
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
            }
            .ignoresSafeArea(.container, edges: .bottom)
            .onAppear { bottomInset = geo.safeAreaInsets.bottom }
            .onChange(of: geo.safeAreaInsets.bottom) { _, v in bottomInset = v }
        }
        .environment(\.mwInSheet, true)
        .mwScreenBackground()
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .presentationDetents([compactDetent, .large], selection: detentSelection)
        .presentationDragIndicator(.visible)
        .presentationContentInteraction(.scrolls)
        .presentationSizing(.form)
        .modifier(MWOnboardingBackground())
    }

    /// Derived from `expanded` so the selection always names a detent of the current set, even while the
    /// compact height follows the measured text.
    private var detentSelection: Binding<PresentationDetent> {
        Binding(get: { expanded ? .large : compactDetent }, set: { expanded = $0 == .large })
    }

    /// Height of the compact detent (the sheet above the home indicator inset): hero plus measured text and
    /// buttons, the buttons reaching into the inset; capped so a sliver of the app stays visible above it.
    private var compactHeight: CGFloat {
        guard detailsHeight > 0, footerHeight > 0 else { return Self.fallbackHeight }
        let content = (detailsHeight + footerHeight - bottomInset) / (1 - Self.heroShare)
        let screen = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.bounds.height ?? 874
        return min(content.rounded(.up), (screen * 0.86).rounded())
    }

    private var compactDetent: PresentationDetent { .height(compactHeight) }

    private var hero: some View {
        MobileWidgetsCollage(templates: model.templates)
            .background(MStyle.fg.opacity(0.04))
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 28, bottomLeadingRadius: 0,
                                              bottomTrailingRadius: 0, topTrailingRadius: 28, style: .continuous))
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.72),
                                         .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .padding(.horizontal, 10)
            .padding(.top, Self.heroTopInset)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Beta")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(MStyle.primary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(MStyle.primary.opacity(0.16), in: Capsule())
            Text("Make your own widgets")
                .font(.title.weight(.bold))
                .foregroundStyle(MStyle.fg)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)
            Text("Put what you check every day on your Home Screen.")
                .font(.callout)
                .foregroundStyle(MStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 12) {
                row("calendar", "Trip countdowns, tides, GitHub inbox")
                row("desktopcomputer", "Agent runs, limits, and PRs, live from your Mac")
                row("paintpalette", "Any color or layout you ask for")
            }
            .padding(.top, 18)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, Self.fadeHeight)
    }

    private var footer: some View {
        VStack(spacing: 2) {
            Button(action: onBrowse) {
                Text("Browse templates")
                    .font(.headline)
                    .foregroundStyle(MStyle.screen)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(MStyle.fg, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("widgets.onboarding.browse")
            Button(action: onDismiss) {
                Text("Not now")
                    .font(.body.weight(.medium))
                    .foregroundStyle(MStyle.fg)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("widgets.onboarding.notNow")
        }
        .padding(.horizontal, 24)
        .padding(.top, 4)
        // The content ignores the bottom inset: "Not now" sits about 12 pt above the home indicator.
        .padding(.bottom, bottomInset > 0 ? max(bottomInset - 22, 10) : 16)
    }

    private func row(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Image(systemName: symbol)
                .font(.callout.weight(.medium))
                .foregroundStyle(MStyle.fg)
                .frame(width: iconWidth)
            Text(text)
                .font(.callout)
                .foregroundStyle(MStyle.fg.opacity(0.86))
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Liquid Glass on iOS 26, the app background before.
private struct MWOnboardingBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) { content } else { content.presentationBackground(MStyle.screen) }
    }
}

/// Hero: a tilted grid of real template widgets, like the Claude sheet's collage (the sheet clips and fades it).
struct MobileWidgetsCollage: View {
    let templates: [CustomWidgetTemplate]

    /// Columns of (template id, family); medium cards span two columns' worth of height in a column.
    private static let columns: [[(String, String)]] = [
        [("water", "small"), ("trip-countdown", "small"), ("sprint-status", "small")],
        [("world-clocks", "small"), ("weather", "small"), ("unread-counts", "small")],
        [("tide-chart", "small"), ("workout-today", "small"), ("agents-at-work", "small")],
        [("sprint-status", "small"), ("water", "small"), ("world-clocks", "small")],
        [("weather", "small"), ("trip-countdown", "small"), ("tide-chart", "small")],
    ]

    private func sample(_ id: String) -> CustomWidget? { templates.first { $0.id == id }?.widget }

    var body: some View {
        let scale: CGFloat = 0.62
        let side = 170 * scale
        GeometryReader { geo in
            HStack(alignment: .top, spacing: 12) {
                ForEach(Array(Self.columns.enumerated()), id: \.offset) { i, column in
                    VStack(spacing: 12) {
                        ForEach(Array(column.enumerated()), id: \.offset) { _, cell in
                            if let w = sample(cell.0) {
                                CustomWidgetCard(widget: w, family: cell.1, interactive: false, scale: scale)
                                    .shadow(color: .black.opacity(0.18), radius: 10, y: 6)
                            } else {
                                RoundedRectangle(cornerRadius: 24 * scale, style: .continuous)
                                    .fill(MStyle.fg.opacity(0.08))
                                    .frame(width: side, height: side)
                            }
                        }
                    }
                    .offset(y: i.isMultiple(of: 2) ? -side * 0.55 : 0)
                }
            }
            .rotationEffect(.degrees(-12))
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

// MARK: - Gallery

struct MobileWidgetGalleryScreen: View {
    @Bindable var store: FondationStoreViewModel
    var onAdded: (CustomWidget) -> Void = { _ in }
    @State private var model = CustomWidgetsModel.shared
    @State private var selected: CustomWidgetTemplate?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if model.templates.isEmpty {
                    if model.loading || store.isConnected {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                    } else {
                        MSNote("Connect to your Mac to see the templates.")
                    }
                }
                ForEach(model.templates) { t in
                    Button { selected = t } label: { tile(t) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("widgets.template.\(t.id)")
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 40)
            .pageInfoNote(PageInfoText.localized("Templates"),
                          PageInfoText.localized("Start from a template, then ask an agent to change anything: the data, the colors, the layout."))
        }
        .scrollIndicators(.hidden)
        .mwScreenBackground()
        .navigationTitle("Templates")
        .navigationBarTitleDisplayMode(.inline)
        .msPageInfo()
        .sheet(item: $selected) { t in
            MobileWidgetTemplateSheet(store: store, template: t) { w in selected = nil; onAdded(w) }
        }
        .task { await model.load(store.baseURL, templates: true) }
    }

    private func tile(_ t: CustomWidgetTemplate) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    CustomWidgetCard(widget: t.widget, family: "small", interactive: false, scale: 0.8)
                    CustomWidgetCard(widget: t.widget, family: "medium", interactive: false, scale: 0.8)
                }
            }
            .scrollIndicators(.hidden)
            .allowsHitTesting(false)
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t.name).textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
                    Text(t.description).textFont(14).foregroundStyle(MStyle.muted)
                }
                Spacer()
                Image(systemName: "chevron.right").glyphFont(13, weight: .semibold).foregroundStyle(MStyle.chevron)
            }
        }
        .contentShape(Rectangle())
    }
}

/// One template: its three sizes, "Add widget" and "Customize in chat".
struct MobileWidgetTemplateSheet: View {
    @Bindable var store: FondationStoreViewModel
    let template: CustomWidgetTemplate
    var onAdded: (CustomWidget) -> Void
    @State private var family = "medium"
    @State private var model = CustomWidgetsModel.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Picker("Size", selection: $family) {
                        Text("Small").tag("small")
                        Text("Medium").tag("medium")
                        Text("Large").tag("large")
                    }
                    .pickerStyle(.segmented)
                    CustomWidgetCard(widget: template.widget, family: family, interactive: false)
                        .shadow(color: .black.opacity(0.16), radius: 16, y: 8)
                        .frame(height: 382, alignment: .center)
                        .animation(MobileMotion.snappy, value: family)
                    Text(template.description).textFont(15).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    if let e = model.error { Text(e).textFont(13).foregroundStyle(MStyle.danger) }
                }
                .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 4) {
                    Button {
                        Task { if let w = await model.install(template) { onAdded(w) } }
                    } label: {
                        HStack {
                            if model.busyTemplate == template.id { ProgressView().tint(MStyle.screen) }
                            Text("Add widget")
                        }
                        .textFont(17, weight: .semibold)
                        .foregroundStyle(MStyle.screen)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(MStyle.fg, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.isConnected || model.busyTemplate != nil)
                    .accessibilityIdentifier("widgets.template.add")
                    Button {
                        MobileWidgetsChat.start(prompt: template.prompt)
                        dismiss()
                    } label: {
                        Label("Customize in chat", systemImage: "bubble.left.and.text.bubble.right")
                            .textFont(16, weight: .medium)
                            .foregroundStyle(MStyle.fg)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 8)
                .background { MWBottomScrim() }
            }
            .mwScreenBackground()
            .navigationTitle(template.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .mwSheetChrome()
    }
}

enum MobileWidgetsChat {
    /// Opens a new task with the prompt as its draft (and on the clipboard, if the composer has another draft).
    @MainActor static func start(prompt: String) {
        MobilePendingTasks.shared.saveDraft(projectId: nil, text: prompt)
        UIPasteboard.general.string = prompt
        NotificationCenter.default.post(name: CustomWidgetNotifications.dismiss, object: nil)
        NotificationCenter.default.post(name: Notification.Name("fondation.command"), object: "compose")
    }
}

// MARK: - My widgets

struct MobileMyWidgetsScreen: View {
    @Bindable var store: FondationStoreViewModel
    var highlight: String?
    @State private var model = CustomWidgetsModel.shared
    @State private var showGallery = false
    @State private var confirmDelete: CustomWidget?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if model.widgets.isEmpty {
                    empty
                } else {
                    ForEach(model.widgets) { w in row(w) }
                }
                if let e = model.error, !model.widgets.isEmpty {
                    Text(e).textFont(13).foregroundStyle(MStyle.danger)
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 40)
            .pageInfoNote(PageInfoText.localized("Add to your Home Screen"), model.widgets.isEmpty ? nil : PageInfoText.localized(Self.howTo))
        }
        .scrollIndicators(.hidden)
        .msPageInfo()
        .mwScreenBackground()
        .navigationTitle("Widgets")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showGallery = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Browse templates")
            }
        }
        .navigationDestination(isPresented: $showGallery) {
            MobileWidgetGalleryScreen(store: store) { _ in showGallery = false }
        }
        .refreshable { await model.load(store.baseURL) }
        .task { await model.load(store.baseURL) }
        .confirmationDialog("Delete this widget?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible, presenting: confirmDelete) { w in
            Button("Delete \(w.name)", role: .destructive) { Task { await model.delete(w) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It disappears from your Home Screen too.")
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Image(systemName: "square.grid.2x2").glyphFont(34, weight: .medium).foregroundStyle(MStyle.muted)
                .padding(.top, 60)
            Text("No widgets yet").textFont(20, weight: .semibold).foregroundStyle(MStyle.fg)
            Text("Pick a template, or ask any agent: \"Make me a widget that shows...\"")
                .textFont(15).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
            Button { showGallery = true } label: {
                Text("Browse templates").textFont(16, weight: .semibold).foregroundStyle(MStyle.screen)
                    .padding(.horizontal, 22).frame(minHeight: 44).background(MStyle.fg, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
    }

    /// Behind the page's info button (issue #14).
    private static let howTo = "To add one to your Home Screen: touch and hold the Home Screen, tap Edit, Add Widget, Fondation, then Custom widget. Touch and hold the widget to pick which one it shows."

    private func row(_ w: CustomWidget) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(["small", "medium", "large"].filter { w.layouts[$0] != nil }, id: \.self) { f in
                        CustomWidgetCard(widget: w, family: f, scale: f == "large" ? 0.62 : 0.8)
                    }
                }
            }
            .scrollIndicators(.hidden)
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(w.name).textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
                    if !w.description.isEmpty {
                        Text(w.description).textFont(14).foregroundStyle(MStyle.muted)
                    }
                    if let e = w.errorSummary {
                        Label(e, systemImage: "exclamationmark.triangle.fill")
                            .textFont(13).foregroundStyle(MStyle.warning).lineLimit(3)
                    }
                }
                Spacer()
                Menu {
                    if !w.sources.isEmpty {
                        Button { Task { await model.refresh(w) } } label: { Label("Refresh now", systemImage: "arrow.clockwise") }
                    }
                    if let t = w.threadId {
                        Button {
                            NotificationCenter.default.post(name: CustomWidgetNotifications.dismiss, object: nil)
                            NotificationCenter.default.post(name: .mobileB2PushThread, object: t)
                        } label: { Label("Open the chat that made it", systemImage: "bubble.left") }
                    }
                    Button {
                        MobileWidgetsChat.start(prompt: "Change my Fondation widget \"\(w.name)\" (id \(w.id)): ")
                    } label: { Label("Change in chat", systemImage: "wand.and.stars") }
                    Button(role: .destructive) { confirmDelete = w } label: { Label("Delete", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis").glyphFont(20).foregroundStyle(MStyle.muted)
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("More for \(w.name)")
            }
        }
        .padding(14)
        .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSHome.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: MSHome.radius, style: .continuous)
            .strokeBorder(highlight == w.id ? MStyle.primary : .clear, lineWidth: 1.5))
    }
}

// MARK: - Sheet chrome

private struct MWInSheetKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True inside the widgets sheets: screens leave their background to the sheet (Liquid Glass on iOS 26).
    var mwInSheet: Bool {
        get { self[MWInSheetKey.self] }
        set { self[MWInSheetKey.self] = newValue }
    }
}

/// Screen background: opaque when pushed, the sheet's own glass when presented on iOS 26.
struct MWScreenBackground: ViewModifier {
    @Environment(\.mwInSheet) private var inSheet

    func body(content: Content) -> some View {
        if inSheet, #available(iOS 26.0, *) {
            content.scrollContentBackground(.hidden)
        } else {
            content.background(MStyle.screen.ignoresSafeArea())
        }
    }
}

/// Half-height sheet that grows to full height: medium first, grabber visible, content scrolls inside,
/// Liquid Glass on iOS 26 (no opaque background), a form sheet on iPad.
struct MWSheetChrome: ViewModifier {
    @State private var detent: PresentationDetent = .medium

    func body(content: Content) -> some View {
        let base = content
            .environment(\.mwInSheet, true)
            .presentationDetents([.medium, .large], selection: $detent)
            .presentationDragIndicator(.visible)
            .presentationContentInteraction(.scrolls)
            .presentationSizing(.form)
        if #available(iOS 26.0, *) {
            base
        } else {
            base.presentationBackground(MStyle.screen)
        }
    }
}

/// Soft material under pinned sheet buttons, so scrolled content never shows through their labels.
struct MWBottomScrim: View {
    var body: some View {
        Rectangle()
            .fill(.regularMaterial)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.3)],
                                 startPoint: .top, endPoint: .bottom))
            .ignoresSafeArea(edges: .bottom)
    }
}

extension View {
    func mwScreenBackground() -> some View { modifier(MWScreenBackground()) }
    func mwSheetChrome() -> some View { modifier(MWSheetChrome()) }
}

// MARK: - Presentation (sheet host, deep links, first-run onboarding)

enum MobileWidgetsRoute: Identifiable, Equatable {
    case onboarding
    case mine(highlight: String?)
    case gallery

    var id: String {
        switch self {
        case .onboarding: "onboarding"
        case .mine(let h): "mine:\(h ?? "")"
        case .gallery: "gallery"
        }
    }

    static func from(path: String) -> MobileWidgetsRoute {
        switch path {
        case "", "/": .mine(highlight: nil)
        case "/onboarding": .onboarding
        case "/gallery", "/templates": .gallery
        default: .mine(highlight: String(path.dropFirst()))
        }
    }
}

/// Presents the widgets screens over the app; shows the onboarding once, after the first connection.
struct MobileWidgetsHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("fondation.mobile.widgets.onboardingSeen") private var onboardingSeen = false
    @State private var route: MobileWidgetsRoute?
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .sheet(item: $route) { r in
                switch r {
                case .onboarding:
                    // Sets its own detents (sized to its text), so no mwSheetChrome here.
                    MobileWidgetsOnboardingSheet(onBrowse: { onboardingSeen = true; route = .gallery },
                                                 onDismiss: { onboardingSeen = true; route = nil })
                case .gallery:
                    NavigationStack {
                        MobileWidgetGalleryScreen(store: store) { w in route = .mine(highlight: w.id) }
                            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { route = nil } } }
                    }
                    .mwSheetChrome()
                case .mine(let h):
                    NavigationStack {
                        MobileMyWidgetsScreen(store: store, highlight: h)
                            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { route = nil } } }
                    }
                    .mwSheetChrome()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: CustomWidgetNotifications.open)) { n in
                let next = (n.object as? String).map(MobileWidgetsRoute.from(path:)) ?? .mine(highlight: nil)
                if route == nil { route = next } else { route = nil; Task { try? await Task.sleep(for: .milliseconds(450)); route = next } }
            }
            .onReceive(NotificationCenter.default.publisher(for: CustomWidgetNotifications.dismiss)) { _ in route = nil }
            .task(id: "\(store.isConnected)|\(MobileDockState.shared.atChatsHome)") {
                #if DEBUG
                if MobileWidgetRenders.requested { // design-check renders, Debug builds only
                    await CustomWidgetsModel.shared.load(store.baseURL, templates: true)
                    MobileWidgetRenders.run(templates: CustomWidgetsModel.shared.templates)
                }
                #endif
                // Test hook: FONDATION_WIDGETS=onboarding|gallery|mine opens that screen at launch.
                if let r = UserDefaults.standard.string(forKey: "FONDATION_WIDGETS") {
                    try? await Task.sleep(for: .milliseconds(1200))
                    route = MobileWidgetsRoute.from(path: r == "mine" ? "" : "/\(r)")
                    return
                }
                // Only on the Chats list: never over a thread opened or restored at launch.
                guard store.isConnected, !onboardingSeen, MobileDockState.shared.atChatsHome else { return }
                try? await Task.sleep(for: .seconds(2))
                if route == nil, !onboardingSeen, MobileDockState.shared.atChatsHome { route = .onboarding }
            }
            .task(id: "\(store.baseURL.absoluteString)|\(scenePhase == .active)") {
                // Keeps the App Group copy fresh while the app is open (the extension also pulls on its own).
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    if store.isConnected { await CustomWidgetsModel.shared.load(store.baseURL) }
                    try? await Task.sleep(for: .seconds(60))
                }
            }
    }
}
