import SwiftUI
import UniformTypeIdentifiers

// The viewer of an artifact (#31), one for the iPhone, the iPad and the Mac: the live page on the
// whole screen, its versions, and a field to ask for a change. Presentation:
// ArtifactViewerPresenter.swift.

enum ArtifactViewerMetrics {
    /// Half of the field and of the pill when they hold one line.
    static let barRadius: CGFloat = 24
    static let pillRadius: CGFloat = 17
}

struct ArtifactViewer: View {
    @Bindable var model: ArtifactViewerModel
    var onClose: () -> Void = {}
    /// The page on screen, for the swipe that closes the viewer.
    var onHost: (ArtifactPageHost) -> Void = { _ in }
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    private var textScale = ArtifactTextScale()
    @State private var link: URL?
    @State private var pdf: ArtifactPDFDocument?
    @State private var saving = false
    @State private var notice: String?
    @State private var failed: Set<String> = []
    @State private var reloads = 0
    @State private var width: CGFloat = 390
    /// Background of a page with its own look.
    @State private var ownGround: UInt32?
    @FocusState private var writing: Bool

    init(model: ArtifactViewerModel, onClose: @escaping () -> Void = {}, onHost: @escaping (ArtifactPageHost) -> Void = { _ in }) {
        self.model = model
        self.onClose = onClose
        self.onHost = onHost
    }

    private var look: ArtifactLook { .now(scheme, textScale: textScale.value) }
    private var currentHTML: String { model.html(model.shown) ?? "" }

    var body: some View {
        let look = look
        ZStack {
            ground(look).ignoresSafeArea()
            pages(look)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottom(look) }
        #if os(iOS)
        .safeAreaInset(edge: .top, spacing: 0) { topBar }
        #else
        .toolbar { toolbar }
        .navigationTitle(model.title)
        #endif
        .task(id: model.versionsKey) { await model.loadVersions() }
        .task(id: model.older) { if let v = model.older { await model.loadPage(v) } }
        .task(id: model.shown) { await model.loadPage(model.shown) }
        .onChange(of: model.card.version) { old, new in
            guard new > old, old > 0 else { return }
            model.versionChanged()
            Haptics.success()
            say("Updated")
        }
        .task(id: notice) {
            guard notice != nil else { return }
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled { notice = nil }
        }
        .alert(link.map(ArtifactNavigation.question) ?? "", isPresented: Binding(get: { link != nil }, set: { if !$0 { link = nil } }), presenting: link) { url in
            Button("Cancel", role: .cancel) {}
            Button("Open") { McpAppBridge.open(url) }
        } message: { url in
            Text(url.absoluteString)
        }
        .fileExporter(isPresented: $saving, document: pdf, contentType: .pdf,
                      defaultFilename: ArtifactExport.fileName(model.title)) { result in
            pdf = nil
            if case .success = result { say("Saved") }
        }
        .animation(FMotion.snappy, value: model.browsing)
        .animation(FMotion.snappy, value: model.comparing)
        .animation(FMotion.fade, value: model.status)
        .animation(FMotion.fade, value: notice)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.artifact.viewer")
        #if os(iOS)
        .accessibilityAction(.escape, onClose)
        #endif
    }

    private func ground(_ look: ArtifactLook) -> Color {
        guard model.card.design == "own", !model.comparing, let ownGround else { return FStyle.hex(look.page) }
        return FStyle.hex(ownGround)
    }

    private func say(_ text: String) {
        notice = text
        AccessibilityNotification.Announcement(text).post()
    }

    // MARK: Pages

    @ViewBuilder private func pages(_ look: ArtifactLook) -> some View {
        if model.comparing, let older = model.older {
            VStack(spacing: 0) {
                pane(older, look)
                Rectangle().fill(DataSurface.separator(scheme)).frame(height: 1)
                pane(model.card.version, look)
            }
        } else {
            page(model.shown, look, bleeds: true)
        }
    }

    private func pane(_ version: Int, _ look: ArtifactLook) -> some View {
        let name = ArtifactVersionText.name(version, current: model.card.version)
        return VStack(alignment: .leading, spacing: 0) {
            Text(name).textFont(13, weight: .semibold)
                .foregroundStyle(DataSurface.primary(scheme))
                .padding(.horizontal, 16).padding(.vertical, 8)
                .accessibilityAddTraits(.isHeader)
            page(version, look, bleeds: false)
        }
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
        .accessibilityIdentifier("fd.artifact.pane")
    }

    @ViewBuilder private func page(_ version: Int, _ look: ArtifactLook, bleeds: Bool) -> some View {
        let id = "\(model.card.id)#\(version)"
        if failed.contains(id) || model.missing.contains(version) {
            problem(version, id)
        } else if let html = model.html(version), !html.isEmpty, version > 0 {
            GeometryReader { room in
                ArtifactCovered(!bleeds || model.compared, size: room.size, picture: { model.still(version, look, width: room.size.width) }) { shown in
                    ArtifactPageView(pageID: id, html: html, look: look, label: model.title,
                                     insets: bleeds ? room.safeAreaInsets : EdgeInsets(),
                                     onShown: { uncover(); shown() },
                                     onFailed: { failed.insert(id) },
                                     onLink: { if link == nil { link = $0 } },
                                     onForm: { model.fill($0) },
                                     onGround: { ownGround = $0 },
                                     onHost: { model.page = $0; onHost($0) })
                        // Not at the sides: a folded iPhone or a turned one has the camera and the clock there.
                        .ignoresSafeArea(edges: bleeds ? .vertical : [])
                        .overlay(alignment: .top) {
                            if bleeds, version == model.card.version, let picture = model.openingPicture {
                                Group {
                                    if picture.standsIn(at: room.size.width) {
                                        ArtifactStandInView(picture: picture, width: room.size.width)
                                    } else {
                                        ProgressView().frame(width: room.size.width, height: room.size.height)
                                    }
                                }
                                .allowsHitTesting(false)
                                .transition(.opacity)
                            }
                        }
                }
            }
            .id("\(bleeds ? "page" : id)-\(reloads)")
        } else if model.card.phase == .creating {
            Color.clear
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The page is on screen: the picture of the card leaves.
    private func uncover() {
        guard model.opening != nil else { return }
        withAnimation(FMotion.fade) { model.opening = nil }
    }

    private func problem(_ version: Int, _ id: String) -> some View {
        VStack(spacing: 12) {
            Text(model.missing.contains(version) ? "This version did not load" : "This page did not load")
                .textFont(17).foregroundStyle(FStyle.hex(ArtifactTokens.secondaryHex(scheme)))
                .multilineTextAlignment(.center)
            Button("Retry") {
                failed.remove(id)
                reloads += 1
                Task { await model.loadPage(version) }
            }
            .textFont(17, weight: .semibold)
            .buttonStyle(.plain)
            .foregroundStyle(FStyle.hex(ArtifactTokens.linkHex(scheme)))
            .frame(minHeight: 44)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Controls

    private var hasVersions: Bool { model.card.versionCount > 1 }

    private var versionsButton: some View {
        Button { model.browsing.toggle() } label: { Image(systemName: "clock.arrow.circlepath") }
            .accessibilityLabel("Versions")
            .accessibilityAddTraits(model.browsing ? .isSelected : [])
            .help("Versions")
            .accessibilityIdentifier("fd.artifact.versions")
    }

    private var compareButton: some View {
        Button { Task { await model.compare(look) } } label: { Image(systemName: "rectangle.split.1x2") }
            .accessibilityLabel("Compare with the current version")
            .accessibilityAddTraits(model.comparing ? .isSelected : [])
            .help("Compare with the current version")
            .disabled(model.older == nil)
            .accessibilityIdentifier("fd.artifact.compare")
    }

    private var shareMenu: some View {
        Menu {
            ShareLink(item: ArtifactPDF(title: model.title, html: currentHTML), preview: SharePreview(model.title, icon: ArtifactSharePicture.image(page: model.picture(look)))) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            Button("Copy as Image", systemImage: "doc.on.doc") { Task { await copy() } }
            Button("Save as PDF", systemImage: "arrow.down.to.line") { Task { await save() } }
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .disabled(currentHTML.isEmpty || !model.card.hasPage)
        .accessibilityLabel("Share")
        .help("Share")
        .accessibilityIdentifier("fd.artifact.share")
    }

    private func copy() async {
        guard let image = await ArtifactExport.picture(currentHTML, look: look, width: min(max(width, 320), 760), scale: displayScale) else {
            say("Could not copy")
            return
        }
        ArtifactExport.copy(image)
        Haptics.success()
        say("Copied")
    }

    private func save() async {
        guard let data = await ArtifactExport.pdf(currentHTML) else {
            say("Could not make the PDF")
            return
        }
        pdf = ArtifactPDFDocument(data: data)
        saving = true
    }

    #if os(iOS)
    private var topBar: some View {
        HStack(spacing: 10) {
            Button(action: onClose) { Image(systemName: "xmark") }
                .accessibilityLabel("Close")
                .accessibilityIdentifier("fd.artifact.close")
                .modifier(ArtifactRoundControl())
            Spacer()
            if model.browsing { compareButton.modifier(ArtifactRoundControl(on: model.comparing)) }
            if hasVersions { versionsButton.modifier(ArtifactRoundControl(on: model.browsing)) }
            shareMenu.modifier(ArtifactRoundControl())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        // The page fades out under the buttons. Two versions side by side start below the bar: nothing to hide.
        .background {
            if !model.comparing || model.older == nil {
                HeaderFade(ground: ground(look)).ignoresSafeArea(edges: [.top, .horizontal]).padding(.bottom, -HeaderFade.tail)
            }
        }
        .accessibilityElement(children: .contain)
        // With Reduce Motion there is no zoom to drag back: any swipe down on the bar closes.
        .simultaneousGesture(DragGesture(minimumDistance: 24, coordinateSpace: .global).onEnded { g in
            let velocity = FMotion.reduced ? CGSize(width: 0, height: 1_000) : g.velocity
            if ArtifactSwipe.flickCloses(moved: g.translation, velocity: velocity) { onClose() }
        })
    }
    #else
    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if model.browsing { compareButton }
            if hasVersions { versionsButton }
            shareMenu
        }
    }
    #endif

    // MARK: Bottom

    private func bottom(_ look: ArtifactLook) -> some View {
        VStack(spacing: 8) {
            if let notice { ArtifactStatusPill(status: .none, notice: notice) {} }
            else if model.status != .none { ArtifactStatusPill(status: model.status, notice: nil) { Task { await model.retry() } } }
            if model.browsing {
                ArtifactVersionStrip(model: model, look: look)
            } else {
                askField
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
        // The page passes under the field without a line of text cut across it.
        .background {
            LinearGradient(colors: [ground(look).opacity(0), ground(look).opacity(0.98)],
                           startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.5))
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
    }

    private var askField: some View {
        HStack(alignment: .bottom, spacing: 6) {
            ArtifactAskInput(text: $model.draft)
                .focused($writing)
                .padding(.leading, 18)
                .padding(.vertical, 12)
                #if os(macOS)
                .onSubmit(send)
                #endif
            if !model.draft.isEmpty || model.sending == .sending {
                Button(action: send) {
                    Group {
                        if model.sending == .sending { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.up").glyphFont(15, weight: .semibold) }
                    }
                    .foregroundStyle(FStyle.onAccent(scheme))
                    .frame(width: 32, height: 32)
                    .background(FStyle.accent(scheme), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model.canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel("Send")
                .accessibilityIdentifier("fd.artifact.send")
                .transition(.opacity)
            }
        }
        .padding(.trailing, 2)
        .frame(minHeight: 48)
        .fondationGlass(RoundedRectangle(cornerRadius: ArtifactViewerMetrics.barRadius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: ArtifactViewerMetrics.barRadius, style: .continuous))
        .onTapGesture { writing = true }
    }

    private func send() {
        guard model.canSend else { return }
        writing = false
        Haptics.play(.send)
        Task { await model.send() }
    }
}

// MARK: - Parts

/// The text of the field. The prompt of a text field stays on one line and is cut when the text is large:
/// here it is a text of its own, which wraps.
struct ArtifactAskInput: View {
    @Binding var text: String
    @Environment(\.colorScheme) private var scheme
    static let prompt = "Ask for a change"

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(Self.prompt)
                    .foregroundStyle(FStyle.hex(ArtifactTokens.secondaryHex(scheme)))
                    .fixedSize(horizontal: false, vertical: true)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            TextField("", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .accessibilityLabel(Self.prompt)
                .accessibilityIdentifier("fd.artifact.ask")
        }
        .textFont(17)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#if os(iOS)
private struct ArtifactRoundControl: ViewModifier {
    var on = false
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .buttonStyle(ArtifactGlyphStyle(color: on ? FStyle.hex(ArtifactTokens.linkHex(scheme)) : DataSurface.primary(scheme)))
            .menuStyle(.button)
            .fondationGlass(Circle(), interactive: true)
    }
}

private struct ArtifactGlyphStyle: ButtonStyle {
    let color: Color
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .glyphFont(17, weight: .medium)
            .foregroundStyle(color)
            .opacity(!enabled ? 0.35 : configuration.isPressed ? 0.6 : 1)
            .frame(width: 44, height: 44)
            .contentShape(Circle())
    }
}
#endif

/// One line over the field: the agent works, a change failed, or what was just done.
private struct ArtifactStatusPill: View {
    let status: ArtifactViewerModel.Status
    let notice: String?
    let retry: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 8) {
            if case .working = status { ProgressView().controlSize(.mini) }
            Text(text).textFont(15).foregroundStyle(DataSurface.primary(scheme)).multilineTextAlignment(.leading)
            if case .problem(_, retry: true) = status {
                Button("Retry", action: retry)
                    .buttonStyle(.plain)
                    .textFont(15, weight: .semibold)
                    .foregroundStyle(FStyle.hex(ArtifactTokens.linkHex(scheme)))
                    .frame(minHeight: DataMetrics.minTarget)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 34)
        .fondationGlass(RoundedRectangle(cornerRadius: ArtifactViewerMetrics.pillRadius, style: .continuous))
        .accessibilityIdentifier("fd.artifact.status")
        .transition(.opacity)
    }

    private var text: String {
        if let notice { return notice }
        switch status {
        case .none: return ""
        case .working(let s), .waiting(let s), .problem(let s, _): return s
        }
    }
}

/// The versions still kept, oldest first, each with its picture.
struct ArtifactVersionStrip: View {
    @Bindable var model: ArtifactViewerModel
    let look: ArtifactLook
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 6) {
            if let v = model.versions.first(where: { $0.version == model.shown }) {
                Text(ArtifactVersionText.detail(v)).textFont(13).lineLimit(2)
                    .foregroundStyle(FStyle.hex(ArtifactTokens.secondaryHex(scheme)))
                    .accessibilityHidden(true) // each thumbnail says its own
            }
            if model.versions.isEmpty { empty } else { strip }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .fondationGlass(RoundedRectangle(cornerRadius: ArtifactViewerMetrics.barRadius, style: .continuous))
    }

    private var empty: some View {
        HStack(spacing: 12) {
            if model.versionsMissing {
                Text("Versions did not load").foregroundStyle(FStyle.hex(ArtifactTokens.secondaryHex(scheme)))
                Button("Retry") { Task { await model.loadVersions() } }
                    .fontWeight(.semibold)
                    .buttonStyle(.plain)
                    .foregroundStyle(FStyle.hex(ArtifactTokens.linkHex(scheme)))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .textFont(15)
        .frame(minHeight: 44)
        .padding(.horizontal, 14)
    }

    private var strip: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 4) { thumbs }.padding(.horizontal, 8)
            ScrollViewReader { scroller in
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 4) { thumbs }.padding(.horizontal, 8)
                }
                .scrollIndicators(.hidden)
                .defaultScrollAnchor(.trailing)
                .onChange(of: model.versions.count) { scroller.scrollTo(model.shown) }
                // Another text size changes the width of each one: the selected one stays whole.
                .onAppear { scroller.scrollTo(model.shown) }
                .onChange(of: look.script) { Task { scroller.scrollTo(model.shown) } }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var thumbs: some View {
        ForEach(model.versions) { v in
            ArtifactVersionThumb(model: model, version: v, look: look).id(v.version)
        }
    }
}

private struct ArtifactVersionThumb: View {
    let model: ArtifactViewerModel
    let version: ArtifactDetailDTO.Version
    let look: ArtifactLook
    @Environment(\.colorScheme) private var scheme
    @State private var picture: CGImage?
    @TextSize private var width: CGFloat = 76

    private var selected: Bool { model.shown == version.version }
    private var name: String { ArtifactVersionText.name(version.version, current: model.card.version) }

    private func pick() {
        Haptics.play(.switchChoice)
        model.selected = version.version == model.card.version ? nil : version.version
    }

    var body: some View {
        Button(action: pick) {
            VStack(spacing: 6) {
                ZStack {
                    FStyle.hex(look.page)
                    if let picture {
                        Image(decorative: picture, scale: 1).resizable().scaledToFill()
                    }
                }
                .frame(width: 72, height: 56, alignment: .top)
                .clipShape(RoundedRectangle(cornerRadius: DataMetrics.insetRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: DataMetrics.insetRadius, style: .continuous)
                    .strokeBorder(selected ? FStyle.accent(scheme) : DataSurface.hairline(scheme), lineWidth: selected ? 2 : 0.5))
                Text(name).textFont(12, weight: selected ? .semibold : .regular)
                    .foregroundStyle(DataSurface.primary(scheme))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(width: max(width, 80))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(ArtifactVersionText.detail(version))")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, pick) // `children: .ignore` drops the action of the button
        .accessibilityIdentifier("fd.artifact.version.\(version.version)")
        .task(id: "\(version.version == model.card.version)-\(model.html(version.version) == nil)-\(look.script.hashValue)") {
            await model.loadPage(version.version) // a page that loads later, after Retry, brings its picture
            guard let html = model.html(version.version) else { return }
            await ArtifactPictures.shared.show(.thumb(model.card.id, version.version, html, look)) { picture = $0 }
        }
    }
}
