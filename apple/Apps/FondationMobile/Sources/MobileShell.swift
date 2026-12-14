import FondationKit
import SwiftUI
import PhotosUI
import AVFoundation
import UIKit
import UniformTypeIdentifiers

/// Coque iOS calquée sur la mise en page mobile de T3 Code (web, viewport 393 x 852 et iPad 1024 x 1366) :
/// barre d'en-tête 52 pt (toggle sidebar, fil d'Ariane projet / thread, trois toggles de panneau),
/// sidebar en tiroir (téléphone) ou colonne fixe 256 pt (iPad), écran "What should we work on?",
/// composer T3, panneau droit en tiroir, tiroir terminal et popover "Thread details".
struct MobileShellView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Bindable var store: FondationStoreViewModel
    let voice: VoiceController
    /// Coque native (MobileNativeRoot) : écran poussé dans la pile "Chats", sans tiroir ni en-tête web.
    var embeddedThreadId: String? = nil
    var embeddedProjectId: String? = nil
    var embedded = false

    @State private var showSidebar = false
    @State private var showRightPanel = false
    @State private var showTerminal = false
    @State private var showDetails = false
    @State private var rightSurface: MobileSurface = .diff
    @State private var rightMaximized = false
    @State private var promptText = ""
    @State private var composerExpanded = false
    @State private var showScrollToEnd = false
    @State private var draftProjectId: String?
    @State private var page: MobilePage?
    @State private var showSettings = false
    @State private var searchQuery = ""
    @State private var showSettled = true
    @State private var permission = "full_access"
    @FocusState private var composerFocused: Bool
    @State private var showImporter = false
    @State private var showPhotoPicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var cameraDenied = false
    @State private var pendingAttachments: [AssetRef] = MobileDraftSeed.assets()
    @State private var openedAttachment: MobileAttachmentItem?
    @State private var uploads = MobileScreensUploadQueue() // [ios-screens] envois en cours (MobileScreensUploads.swift)
    /// T3 "Reply to this response" : puce de citation au-dessus du composer, retirée par "Cancel reply".
    @State private var replyQuote: String?
    /// [threads-B2] Position choisie du passage cité (feuille « Choose quote source »), nil = première occurrence.
    @State private var replyQuoteStart: Int?
    @State private var quoteChoices: MobileThreadB2QuoteChoices?
    @State private var sentCitation: MobileScreensSentCitation? // [ios-screens] citation envoyée ouverte
    /// [ios-screens] AssistantCitationSheet : commentaire de la citation, feuille Quote, saut au message.
    @State private var replyComment = ""
    // [ios-screens] éléments de contexte du brouillon (MobileScreensContext.swift).
    @State private var contextRefs: [ComposerContextRecord.Reference] = []
    @State private var b2ContextAlert = false // [threads-B2] IOS-1315/1316
    @State private var openedContext: MobileScreensContextTarget?
    @State private var contextAlert: MobileScreensContextAlert?
    @State private var showQuoteSheet = false
    @State private var quoteJumpId: String?
    @State private var quoteJumpToken = 0
    /// T3 `/clear` : threads dont le prochain message démarre une session neuve.
    @State private var freshSessionThreads: Set<String> = (ProcessInfo.processInfo.environment["FONDATION_FRESH_SESSION"] ?? UserDefaults.standard.string(forKey: "FONDATION_FRESH_SESSION")).map { Set([$0]) } ?? []
    /// Déclencheurs `@` `$` `/` `#` (logique partagée avec le Mac, MobileComposerLogic.swift).
    @State private var triggers = ComposerTriggerController()
    @State private var dictation = MobileDictation.shared
    /// Brouillon de ce composer pour la dictée globale (MobileSettingsGlobalVoice.swift).
    private var voiceKey: String { embeddedThreadId ?? store.selectedThreadId ?? "draft:\(embeddedProjectId ?? "")" }
    private var voiceLabel: String { store.selectedThread?.title ?? "New thread" }
    @State private var showModelPicker = false
    @State private var instructionsPath: String?
    @AppStorage("fondation.mobile.model") private var selectedModelRaw = ""
    /// Thread (ou "draft") pour lequel l'utilisateur a choisi le modèle : seul ce choix change le provider (règle Mac/T3).
    @State private var modelPickedFor: String?
    /// File d'attente (MobileThreadQueue.swift) : feuille "Queued" ouverte, message en cours d'édition.
    @State private var queueSheetThread: String?
    @State private var queuedEdit: MobileQueuedEdit?
    @State private var queuedEditSaving = false
    @State private var approvalFeedbackAlert = false // [ios-threads] T3 ThreadDetailScreen "Approval feedback"
    @AppStorage("fondation.mobile.effort") private var effort = "medium"
    /// T3 ThreadSettingsSheet : interrupteur "Thinking" (descripteur booléen) des modèles Claude et Cursor.
    @AppStorage("fondation.mobile.thinking") private var thinking = true
    @AppStorage("fondation.mobile.fastMode") private var fastModeOn = false
    @AppStorage("fondation.mobile.agent") private var agentPick = ""
    @AppStorage("fondation.mobile.followUp") private var followUpSetting = "queue"

    private var isPad: Bool { sizeClass == .regular }
    /// [ios-screens] Vue partagée iPad : le panneau droit devient un volet inspecteur ancré et réglable.
    private var dockedInspector: Bool { embedded && MobileScreensIPad.split(sizeClass) }
    @AppStorage("fondation.ipad.inspectorWidth") private var inspectorWidth: Double = 380
    private let inspectorThread = MobileScreensInspectorThread.shared // [ios-screens] MobileScreensIPadInspectorThread.swift

    // Split in two for the type checker (Xcode 26 on CI times out on one long chain).
    private var bodyCore: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    if isPad && showSidebarPinned && !embedded {
                        MobileSidebar(store: store, searchQuery: $searchQuery, showSettled: $showSettled,
                                      isDrawer: false, onToggle: { padSidebarHidden = true },
                                      onOpen: open(thread:), onNewThread: startDraft, onPage: openPage)
                            .frame(width: 256)
                            .overlay(alignment: .trailing) { Rectangle().fill(T3.panelDivider(scheme)).frame(width: 1) }
                    }
                    let docked = dockedInspector && showRightPanel
                    mainColumn(width: (isPad && showSidebarPinned && !embedded ? w - 256 : w) - (docked ? inspectorWidth : 0))
                    if docked { // [ios-screens] workspace-inspector-pane.tsx
                        // T3 : "Resize detail pane" pour l'inspecteur de fichiers (workspace-inspector-pane.tsx),
                        // "Resize inspector" pour les autres volets (createWorkspaceStackNavigator.ios.tsx).
                        MobileScreensInspectorDivider(width: Binding(get: { CGFloat(inspectorWidth) }, set: { inspectorWidth = Double($0) }),
                                                      label: rightSurface == .files ? "Resize detail pane" : "Resize inspector")
                        MobileScreensRenderGuard(zone: "inspector", title: "The inspector couldn't be displayed",
                                                 exit: ("Close inspector", { withAnimation(.easeOut(duration: 0.2)) { showRightPanel = false } })) {
                        if let tid = inspectorThread.threadId { // [ios-screens] fil dans l'inspecteur (thread-inspector-header.tsx)
                            MobileScreensInspectorThreadPane(store: store, threadId: tid)
                        } else {
                        MobileRightPanel(store: store, surface: $rightSurface, maximized: $rightMaximized,
                                         detailsActive: showDetails, terminalActive: showTerminal,
                                         onToggleDetails: { showDetails.toggle() },
                                         onToggleTerminal: { showRightPanel = false; showTerminal.toggle() },
                                         onClose: { withAnimation(.easeOut(duration: 0.2)) { showRightPanel = false } },
                                         onQuote: { promptText += $0 }, docked: true)
                        }
                        }
                            .frame(width: inspectorWidth)
                            .frame(maxHeight: .infinity)
                            .background(T3.canvas(scheme).ignoresSafeArea())
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel("Inspector")
                    }
                }

                // Tiroir sidebar (téléphone) : 12 pt de marge à droite, voile sombre derrière (T3 Sheet "Threads").
                if showSidebar && !isPad {
                    Color.black.opacity(0.45).ignoresSafeArea()
                        .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { showSidebar = false } }
                        .accessibilityLabel("Close sidebar")
                    MobileSidebar(store: store, searchQuery: $searchQuery, showSettled: $showSettled,
                                  isDrawer: true, onToggle: { withAnimation(.easeOut(duration: 0.2)) { showSidebar = false } },
                                  onOpen: open(thread:), onNewThread: startDraft, onPage: openPage)
                        .frame(width: w - 12)
                        .frame(maxHeight: .infinity)
                        .background(T3.sidebarOpaque(scheme).ignoresSafeArea())
                        .overlay(alignment: .trailing) { Rectangle().fill(T3.hairline(scheme)).frame(width: 1).ignoresSafeArea() }
                        .transition(.move(edge: .leading))
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Threads")
                }

                // Panneau droit (T3 : Sheet "Workspace panel", 47 pt de marge à gauche sur téléphone).
                if showRightPanel && !dockedInspector {
                    let panelWidth = rightMaximized ? w : (isPad ? min(560, w * 0.55) : w - 47)
                    Color.black.opacity(isPad ? 0.0001 : 0.45).ignoresSafeArea()
                        .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { showRightPanel = false } }
                    MobileRightPanel(store: store, surface: $rightSurface, maximized: $rightMaximized,
                                     detailsActive: showDetails, terminalActive: showTerminal,
                                     onToggleDetails: { showDetails.toggle() },
                                     onToggleTerminal: { showRightPanel = false; showTerminal.toggle() },
                                     onClose: { withAnimation(.easeOut(duration: 0.2)) { showRightPanel = false } },
                                     onQuote: { promptText += $0 })
                        .frame(width: panelWidth, alignment: .leading)
                        .frame(maxHeight: .infinity)
                        .clipped()
                        .background(T3.canvas(scheme).ignoresSafeArea())
                        .overlay(alignment: .leading) { Rectangle().fill(T3.hairline(scheme)).frame(width: 1).ignoresSafeArea() }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .transition(.move(edge: .trailing))
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Workspace panel")
                }

                if showModelPicker && !embedded {
                    Color.black.opacity(0.0001).ignoresSafeArea().onTapGesture { showModelPicker = false }
                        .accessibilityLabel("Close model picker")
                    MobileModelPicker(models: modelOptions, model: selectedModelBinding, fallbackModel: fallbackModelId, effort: $effort,
                                      permission: $permission, permissionLabel: permissionLabel,
                                      onClose: { showModelPicker = false })
                        .padding(.leading, max(12, (w - 252) / 2 - 36))
                        .padding(.top, 5)
                }

                if showDetails {
                    Color.black.opacity(0.0001).ignoresSafeArea().onTapGesture { showDetails = false }
                    MobileThreadDetails(store: store)
                        .frame(width: min(296, w - 24))
                        .padding(.top, 52)
                        .padding(.trailing, 4)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .background(T3.canvas(scheme).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(T3.fg(scheme))
        // [ios-screens] Fil dans l'inspecteur iPad (MobileScreensIPadInspectorThread.swift).
        .task(id: dockedInspector) {
            inspectorThread.available = dockedInspector
            if dockedInspector && inspectorThread.threadId != nil { showRightPanel = true }
        }
        .onChange(of: inspectorThread.threadId) { _, id in
            if id != nil && dockedInspector { withAnimation(.easeOut(duration: 0.2)) { showRightPanel = true } }
        }
        .onChange(of: showRightPanel) { _, on in if !on && dockedInspector { inspectorThread.threadId = nil } }
        .onDisappear { if dockedInspector { inspectorThread.available = false } }
        .modifier(MobileScreensInspectorThreadFullscreenHost(store: store))
        .sheet(isPresented: $showSettings) {
            MobileSettingsSheet(store: store)
        }
        .sheet(isPresented: Binding(get: { queueSheetThread != nil }, set: { if !$0 { queueSheetThread = nil } })) {
            if let tid = queueSheetThread {
                MobileThreadQueueSheet(store: store, threadId: tid, editingRunId: queuedEdit?.runId) { run in
                    queuedEdit = MobileQueuedEdit(threadId: tid, runId: run.runId, originalText: run.text, attachments: run.attachments)
                    promptText = run.text
                    composerExpanded = true
                    composerFocused = true
                }
            }
        }
        .sheet(item: $page) { p in
            MobilePageSheet(store: store, page: p) { issue in
                page = nil
                if let pid = store.activeProject?.id {
                    Task {
                        let tid = await store.createThread(projectId: pid, title: "#\(issue.number) \(issue.title)",
                                                           provider: sendPlan(threadId: nil, threadProvider: nil, projectId: pid).provider)
                        await store.sendTurn(text: "Résoudre l'issue #\(issue.number) : \(issue.title)", threadId: tid)
                    }
                }
            }
        }
        .onAppear {
            if embedded {
                store.selectedThreadId = embeddedThreadId
                if embeddedThreadId == nil {
                    store.currentPage = nil; draftProjectId = embeddedProjectId
                    // [threads-A] T3 composer drafts : le brouillon gardé du projet revient dans le composer.
                    if promptText.isEmpty, let saved = MobilePendingTasks.shared.draftText(projectId: embeddedProjectId) { promptText = saved }
                    // [threads-A] T3 DraftThreadHeader reads the project folder's git status.
                    if let pid = embeddedProjectId { Task { await store.refreshGit(projectId: pid) } }
                }
            }
            applyDebugEnvironment()
        }
        // [threads-A] Brouillon d'un nouveau fil gardé sur l'appareil (ligne « Draft » de la liste).
        .onChange(of: promptText) { _, text in
            if embedded && embeddedThreadId == nil && store.selectedThreadId == nil {
                MobilePendingTasks.shared.saveDraft(projectId: draftProjectId ?? embeddedProjectId, text: text)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mobilePaletteCommand)) { n in // [ios-misc] palette
            switch n.object as? String {
            case "files": rightSurface = .files; withAnimation(.easeOut(duration: 0.2)) { showRightPanel = true }
            case "terminal": if let tid = embeddedThreadId { MobileScreens.push(.terminal(threadId: tid, terminalId: nil)) } else { showTerminal = true }
            case "review": openReview()
            default: break
            }
        }
        .modifier(MobileEmbeddedChrome(enabled: embedded, title: embeddedTitle, subtitle: embeddedSubtitle,
                                       isDraft: embeddedThreadId == nil,
                                       terminalActive: showTerminal, filesActive: showRightPanel && rightSurface == .files,
                                       onTerminal: { // [ios-screens] T3 pousse ThreadTerminal (ThreadRouteScreen.tsx:1142)
                                           if let tid = embeddedThreadId { MobileScreens.push(.terminal(threadId: tid, terminalId: nil)) } else { showTerminal.toggle() }
                                       },
                                       onFiles: { rightSurface = .files; withAnimation(.easeOut(duration: 0.2)) { showRightPanel.toggle() } },
                                       onGit: { rightSurface = .diff; withAnimation(.easeOut(duration: 0.2)) { showRightPanel = true } },
                                       branch: store.selectedThread?.branch ?? "",
                                       gitItems: AnyView(MobileThreadGitMenuItems(store: store, onReview: openReview, isDraft: embeddedThreadId == nil,
                                                                                  draftProjectId: embeddedThreadId == nil ? (draftProjectId ?? embeddedProjectId) : nil))))
        .modifier(MobileThreadGitSheets(store: store, onReview: openReview))
        // [ios-screens] Lien localhost d'un message : aperçu WKWebView (useOpenLocalPreview.ts).
        .environment(\.openURL, OpenURLAction { url in
            if MobileThreadB2.openThreadLink(url, store: store) { return .handled } // [threads-B2] Open thread
            guard embedded, MobileLocalPreviewURL.isLocal(url) else { return .systemAction }
            MobileScreens.push(.localPreview(url: url.absoluteString))
            return .handled
        })
        .environment(\.timelineMobileActions, embedded)
        // [threads-B2] portées de la connexion (T3 canOperateThread) et skills du projet pour les liens d'une réponse.
        .environment(\.timelineCanOperateThread, MobileThreadB2Scopes.shared.canOperateThread)
        .environment(\.questionAnswerField, MobileWave19QuestionAttachmentsHook.field(store: store)) // [wave19] T3 QuestionAttachments
        .environment(\.timelineCanReadHostFiles, MobileThreadB2Scopes.shared.canReadFiles)
        .environment(\.timelineCommandOutputError, { [store] cid in store.commandOutputErrors[cid] })
        .task(id: store.baseURL) { await MobileThreadB2Scopes.shared.load(store.baseURL) }
        .task(id: store.currentPage?.thread.projectId) { await MobileThreadB2.loadSkills(store, projectId: store.currentPage?.thread.projectId) }
    }

    var body: some View {
        bodyCore
        .sheet(isPresented: $showImporter) {
            // fileImporter ne s'ouvrait pas sous le robot : sélecteur UIKit direct (Files, copie locale).
            MobileDocumentPicker { urls in Task { await attach(urls) } }
                .ignoresSafeArea()
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: Binding(get: { showModelPicker && embedded }, set: { showModelPicker = $0 })) {
            MobileThreadSettingsSheet(models: modelOptions, model: selectedModelBinding, fallbackModel: fallbackModelId,
                                      effort: $effort, permission: $permission, promptText: promptText,
                                      onRefresh: { await MobileThreadB2.refreshModels(store) })
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: 10,
                      matching: .any(of: [.images, .videos]))
        .task {
            // [ios-screens] FONDATION_PASTE_PENDING=<n> : n images collées en cours de lecture (T3 pendingImageCount).
            // [ios-screens] FONDATION_CONTEXT_FIXTURE=1 : un élément de contexte de chaque type dans le brouillon.
            if UserDefaults.standard.string(forKey: "FONDATION_CONTEXT_FIXTURE") == "1" {
                try? await Task.sleep(for: .seconds(0.8))
                contextRefs = MobileScreensContextPaste.fixture(environmentId: store.shell?.environment.environmentId ?? "local", threadId: store.selectedThreadId)
                composerExpanded = true
            }
            if let n = Int(UserDefaults.standard.string(forKey: "FONDATION_PASTE_PENDING") ?? ""), n > 0 {
                uploads.preparing = n
                try? await Task.sleep(for: .seconds(0.8))
                composerExpanded = true
            }
            // Test hook for proof runs (private daemon): attaches a small generated PNG through the same
            // upload path as the photo picker, so attachment flows are checkable without the system picker.
            guard UserDefaults.standard.string(forKey: "FONDATION_TEST_ATTACHMENT") == "1", pendingAttachments.isEmpty,
                  let data = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image(actions: { c in
                      UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
                  }).pngData() else { return }
            uploads.start(store: store, filename: "Photo1.png", mime: "image/png", data: data) { pendingAttachments.append($0) }
            // [ios-screens] la bande de pièces jointes vit dans le composer déplié ; le choix du fil le replie
            // juste après l'ouverture, d'où le délai.
            try? await Task.sleep(for: .seconds(0.8))
            composerExpanded = true
        }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            Task { await attachPhotos(items) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fondationOpenAssistantCitation)) { n in // [ios-screens] puce « Assistant quote »
            if let c = n.object as? AssistantCitation { sentCitation = MobileScreensSentCitation(citation: c) }
        }
        // [ios-screens] contexte du brouillon ou d'un message envoyé (T3 ComposerContextSheet).
        .onReceive(NotificationCenter.default.publisher(for: .fondationAddComposerContext)) { n in
            guard let r = n.object as? ComposerContextRecord else { return }
            contextRefs.append(.init(contextId: r.contextId, record: r))
            composerExpanded = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .fondationOpenComposerContext)) { n in
            if let ref = n.object as? ComposerContextRecord.Reference { openedContext = MobileScreensContextTarget(reference: ref) }
        }
        .sheet(item: $openedContext) { t in
            MobileScreensContextSheet(store: store, target: t, draftAssets: pendingAttachments,
                                      onOpenThread: { tid in store.selectedThreadId = tid })
                .presentationDetents([.medium, .large])
        }
        .alert(contextAlert?.title ?? "", isPresented: Binding(get: { contextAlert != nil }, set: { if !$0 { contextAlert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(contextAlert?.message ?? "") }
        .sheet(item: $sentCitation) { s in
            let source = store.currentPage?.items.first { $0.id == s.citation.messageId }
            MobileScreensQuoteSheet(citation: MobileScreensCitation(text: s.citation.text, messageId: s.citation.messageId, comment: s.citation.comment ?? ""),
                                    draft: "", context: (s.citation.prefix, s.citation.suffix),
                                    onCommentChange: { _ in },
                                    onGoToMessage: { if source != nil { quoteJumpId = s.citation.messageId; quoteJumpToken += 1 } })
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $quoteChoices) { choices in // [threads-B2] T3 « Choose quote source »
            MobileThreadB2QuoteSourceSheet(choices: choices) { c in
                replyQuote = choices.quote
                replyQuoteStart = c.start
                replyComment = ""
                composerExpanded = true
                composerFocused = true
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showQuoteSheet) { // [ios-screens] MobileScreensCitation.swift
            if let q = replyQuote {
                let source = quoteSourceItem(q)
                MobileScreensQuoteSheet(citation: MobileScreensCitation(text: q, messageId: source?.id, comment: replyComment),
                                        draft: promptText,
                                        context: replyQuoteStart.flatMap { st in source?.kind.text.map { MobileThreadB2Quote.context(of: q, in: $0, start: st) } }
                                            ?? MobileScreensQuoteSheet.context(of: q, in: source?.kind.text),
                                        onCommentChange: { replyComment = $0 },
                                        onGoToMessage: { jumpToQuote(q) },
                                        onRemove: { replyQuote = nil; replyComment = "" })
                    .presentationDetents([.medium, .large])
            }
        }
        .sheet(item: $openedAttachment) { item in
            MobileAttachmentScreen(store: store, item: item, onRemove: {
                pendingAttachments.removeAll { $0 == item.asset }
            })
        }
        .fullScreenCover(isPresented: $showCamera) {
            MobileCameraPicker { data in
                uploads.start(store: store, filename: "Photo.jpg", mime: "image/jpeg", data: data) { pendingAttachments.append($0) }
            }
            .ignoresSafeArea()
        }
        .alert("Camera access needed", isPresented: $cameraDenied) {
            Button("Cancel", role: .cancel) {}
            Button("Open Settings") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
        } message: {
            Text("Camera access was denied for this app. Open Settings to enable it.")
        }
        .sheet(item: Binding(get: { instructionsPath.map { MobileIdentifiedPath(path: $0) } },
                             set: { instructionsPath = $0?.path })) { p in
            MobileInstructionsSheet(path: p.path)
        }
        // [ios-screens] Brouillon de triage (MobileScreensTriage) : texte posé à l'ouverture du brouillon sans projet.
        .onAppear { if promptText.isEmpty, let t = MobileScreensTriage.takeDraft(projectId: embeddedProjectId) { promptText = t } }
        .modifier(MSGlobalVoiceOwner(key: voiceKey, text: $promptText))
        .onChange(of: promptText) { old, text in
            // [ios-screens] collage de contexte copié (T3 ComposerEditor importContext).
            if let o = MobileScreensContextPaste.importPasted(previous: old, next: text, existing: contextRefs.count + pendingAttachments.count,
                                                             environmentId: store.shell?.environment.environmentId,
                                                             assetExists: { _ in true }) {
                contextRefs += o.records
                if o.text != text { promptText = o.text }
                if let a = o.alert { contextAlert = MobileScreensContextAlert(title: a.title, message: a.message) }
                let pasted = o.records
                Task { // pièces jointes référencées : lisibles sur cette machine ?
                    // [wave19] T3 ComposerEditor : « Copying context… » pendant l'import.
                    let missing = await MobileWave19ContextImport.shared.during {
                        await MobileScreensContextPaste.missingAttachments(store: store, refs: pasted, local: pendingAttachments)
                    }
                    guard !missing.isEmpty else { return }
                    for i in contextRefs.indices where missing.contains(contextRefs[i].contextId) { contextRefs[i].record?.unavailable = true }
                    if contextAlert == nil {
                        contextAlert = MobileScreensContextAlert(title: "Some context is unavailable",
                            message: "Some attachments could not be copied. Reconnect to the source environment and copy them again.\n\nThose references are marked unavailable.")
                    }
                }
                return
            }
            triggers.update(text: text, store: store, projectId: currentProject?.id ?? store.activeProject?.id)
            if triggers.isOpen { composerExpanded = true }
        }
        .onChange(of: store.selectedThreadId) { _, tid in
            composerExpanded = false
            if let tid { Task { await store.loadThread(tid) } }
        }
    }

    @State private var padSidebarHidden = false
    /// T3 ThreadFeedLoadEarlierControl : chargement de la fenêtre plus ancienne en cours.
    @State private var loadingEarlier = false
    private var showSidebarPinned: Bool { !padSidebarHidden }

    // MARK: - Colonne principale

    @ViewBuilder
    private func mainColumn(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            if !embedded { header(width: width) }
            ZStack(alignment: .bottom) {
                if let tid = store.selectedThreadId, store.currentPage?.thread.id == tid || store.selectedThread != nil {
                    threadView(threadId: tid, width: width)
                } else {
                    newThreadView(width: width)
                }
            }
            .frame(maxHeight: .infinity)
            if showTerminal {
                LiveTerminalView(store: store) { promptText += $0 }
                    .frame(height: 280)
                    .overlay(alignment: .top) { Rectangle().fill(T3.hairline(scheme)).frame(height: 1) }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Terminal")
            }
        }
        .frame(width: width)
    }

    private func header(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            if !isPad || !showSidebarPinned {
                MobileIconButton(icon: .sidebarLeft, label: "Toggle main sidebar", active: showSidebar) {
                    if isPad { padSidebarHidden = false } else { withAnimation(.easeOut(duration: 0.2)) { showSidebar.toggle() } }
                }
                .padding(.leading, 8)
                .padding(.trailing, 12)
            } else {
                Spacer().frame(width: 20)
            }
            breadcrumb
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                MobileIconButton(icon: .panelList, label: "Toggle thread details panel", active: showDetails) { showDetails.toggle() }
                MobileIconButton(icon: .panelBottom, label: "Toggle terminal drawer", active: showTerminal) { showTerminal.toggle() }
                MobileIconButton(icon: .panelRight, label: "Toggle right panel", active: showRightPanel) {
                    withAnimation(.easeOut(duration: 0.2)) { showRightPanel.toggle() }
                }
            }
            .padding(.trailing, 13)
        }
        .frame(height: 52)
    }

    private var embeddedTitle: String {
        // [threads-B1] T3 ThreadScreenFallback « New thread » (Switching branch..., brouillon sans modèle).
        if embeddedThreadId == nil, b1DraftFallback != nil { return "New thread" }
        if embeddedThreadId == nil { return "New chat" }
        return (store.selectedThread ?? store.currentPage?.thread)?.title ?? ""
    }

    /// Sous-titre T3 : "<projet> · <machine>".
    private var embeddedSubtitle: String {
        [currentProject?.name, store.shell?.environment.name, MobileThreadOrigin.label(store.selectedThread, shell: store.shell)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var currentProject: Project? {
        if let t = store.selectedThread { return store.shell?.projects.first { $0.id == t.projectId } }
        if let id = draftProjectId { return store.shell?.projects.first { $0.id == id } }
        return nil
    }

    private var breadcrumb: some View {
        HStack(spacing: 8) {
            Button { startDraft(currentProject?.id) } label: {
                HStack(spacing: 6) {
                    if let p = currentProject {
                        MobileProjectBadge(name: p.name)
                        Text(p.name)
                    } else {
                        NoProjectGlyph()
                        Text("No project")
                    }
                }
                .font(.system(size: 14))
                .foregroundStyle(T3.fgMuted(scheme))
                .lineLimit(1)
                .fixedSize()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New thread in \(currentProject?.name ?? "No project")")
            Text("/").font(.system(size: 14)).foregroundStyle(T3.fgMuted(scheme).opacity(0.6))
            if let t = store.selectedThread ?? store.currentPage?.thread {
                Menu {
                    Button(t.pinned == true ? "Unpin" : "Pin") {
                        Task { await store.updateThread(threadId: t.id, pinned: !(t.pinned == true)) }
                    }
                    Button(t.settledAtMs == nil ? "Settle" : "Un-settle") {
                        Task { await store.settleThread(t.id, settled: t.settledAtMs == nil) }
                    }
                    Button("Copy thread ID") { UIPasteboard.general.string = t.id }
                } label: {
                    Text(t.title)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(T3.fg(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .accessibilityLabel("Thread actions for \(t.title)")
            } else {
                Text("New thread")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(T3.fg(scheme))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }

    /// "Review changes" du menu Git : panneau diff (comme l'ancien bouton Git).
    private func openReview() {
        // [ios-screens] T3 pousse ThreadReview (ReviewSheet.tsx) depuis Git controls / GitOverview.
        if embedded, let tid = embeddedThreadId { MobileScreens.push(.review(threadId: tid)); return }
        rightSurface = .diff
        withAnimation(.easeOut(duration: 0.2)) { showRightPanel = true }
    }

    // MARK: - Nouveau thread

    /// [threads-B1] Écran de repli du brouillon (T3 NewTaskDraftRouteScreen / NewTaskDraftScreen).
    private enum B1DraftFallback { case switching, noModel }
    private var b1DraftFallback: B1DraftFallback? {
        if let p = MobileThreadB1BranchCheckout.shared.pending, p.projectId == (draftProjectId ?? embeddedProjectId) { return .switching }
        if MobileThreadB1NoModelDraft.applies(store) { return .noModel }
        return nil
    }

    @ViewBuilder
    private func newThreadView(width: CGFloat) -> some View {
        switch b1DraftFallback {
        case .switching:
            MobileThreadB1SwitchingBranch()
                .task(id: draftProjectId ?? embeddedProjectId) {
                    if let pid = draftProjectId ?? embeddedProjectId { await MobileThreadB1BranchCheckout.shared.run(store: store, projectId: pid) }
                }
        case .noModel:
            MobileThreadB1NoModelDraft(store: store, text: $promptText)
        case nil:
            b1NewThreadContent(width: width)
                .task(id: draftProjectId ?? embeddedProjectId) { // [threads-B1] partage entrant réservé à ce projet
                    if b1ExtraDraftAttachments.isEmpty {
                        let a = MobileThreadB1Draft.testAttachments(); if !a.isEmpty { pendingAttachments += a }
                        let c = MobileThreadB1Draft.testContext(); if !c.isEmpty { contextRefs += c }
                        b1ExtraDraftAttachments = ["seeded"]
                    }
                    // T3 names the machine of an attached thread from another environment: linked machines.
                    if store.peers.isEmpty, let (d, _) = try? await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/peers")),
                       let list = try? JSONDecoder().decode([PeerLink].self, from: d) { store.peers = list }
                    await MobileThreadB1ShareInbox.shared.importInto(projectId: draftProjectId ?? embeddedProjectId, store: store,
                                                                    onText: { t in if promptText.isEmpty { promptText = t } },
                                                                    onAttachment: { pendingAttachments.append($0) })
                }
                .alert(b1DraftFailure?.title ?? "", isPresented: Binding(get: { b1DraftFailure != nil }, set: { if !$0 { b1DraftFailure = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: { Text(b1DraftFailure?.message ?? "") }
                .alert("Could not switch branch", isPresented: Binding(get: { MobileThreadB1BranchCheckout.shared.failure != nil },
                                                                       set: { if !$0 { MobileThreadB1BranchCheckout.shared.failure = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: { Text(MobileThreadB1BranchCheckout.shared.failure ?? "") }
        }
    }

    private func b1NewThreadContent(width: CGFloat) -> some View {
        let colWidth = min(width - 24, 736)
        return VStack(spacing: 0) {
            Spacer()
            Text("What should we work on?")
                .font(.system(size: isPad ? 30 : 24))
                .kerning(isPad ? -0.75 : -0.4)
                .foregroundStyle(T3.fg(scheme))
                .multilineTextAlignment(.center)
                .frame(height: 32)
                .padding(.bottom, 8)
                .accessibilityAddTraits(.isHeader)
            Menu {
                Button("No project") { draftProjectId = nil }
                ForEach(store.shell?.projects ?? []) { p in
                    Button(p.name) { draftProjectId = p.id }
                }
            } label: {
                Text(currentProject?.name ?? "No project")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(T3.fg(scheme))
            }
            .frame(height: 24)
            .padding(.bottom, 16)
            if let reason = creationFailure { // [threads-B] T3 ThreadCreationFailedCard
                MobileThreadBCreationFailedCard(reason: reason) {
                    creationFailure = nil
                    composerFocused = true
                }
                .frame(width: colWidth).padding(.bottom, 12)
            }
            // [threads-B2] T3 ProjectCloneBanner : clone en arrière-plan du projet choisi.
            MobileThreadB2CloneBanner(store: store, projectId: currentProject?.id, projectName: currentProject?.name)
                .frame(width: colWidth)
            if MobileThreadB1ShareInbox.shared.unavailableFor == (draftProjectId ?? embeddedProjectId), draftProjectId ?? embeddedProjectId != nil {
                Text("The shared content is no longer in the inbox. You can continue editing this task draft.") // [threads-B1]
                    .font(.system(size: 13)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                    .frame(width: colWidth).padding(.bottom, 8)
            }
            if let p = currentProject { // [threads-B1] T3 ProjectCloneBanner
                MobileThreadB1CloneBanner(store: store, project: p) { draftProjectId = nil; dismissDraft() }
                    .frame(width: colWidth).padding(.bottom, 8)
            }
            fullComposer(newThread: true)
                .frame(width: colWidth)
            // T3 NewTaskDraftScreen : Project / Current checkout ou New worktree / Branch (MobileThreadDraftContext.swift).
            MobileDraftContextRow(store: store, project: currentProject, onPickProject: { b1PickProject($0) })
                .frame(width: colWidth, alignment: .leading)
            HStack {
                Spacer()
                permissionsMenu
            }
            .frame(width: colWidth - 16)
            .padding(.top, 8)
            systemBanners.frame(width: colWidth).padding(.top, 8)
            Spacer()
            Spacer().frame(height: 120)
        }
        .frame(maxWidth: .infinity)
    }

    private var modelControlLabel: String {
        let raw = shownModelRaw.isEmpty ? (fallbackModelId ?? "") : shownModelRaw
        let label = modelOptions.first { $0.id == raw }?.label ?? raw
        let effortTitle = MobileEffort(rawValue: effort)?.title ?? "Medium"
        // ComposerModelControl.tsx : "Choose model" quand aucun modèle n'est connu.
        return ["Model and reasoning settings", label.isEmpty ? "Choose model" : label, effortTitle].joined(separator: ", ")
    }

    private var permissionLabel: String {
        switch permission {
        case "supervised": return "Supervised"
        case "auto_accept_edits": return "Auto-accept edits"
        case "full_access": return "Full access"
        default: return "Auto"
        }
    }

    private var permissionsMenu: some View {
        Menu {
            Picker("Permissions", selection: $permission) {
                Text("Supervised").tag("supervised")
                Text("Auto-accept edits").tag("auto_accept_edits")
                Text("Full access").tag("full_access")
            }
        } label: {
            HStack(spacing: 6) {
                T3Icon(name: .shieldOff, size: 14, color: T3.fgMuted(scheme))
                Text(permissionLabel).font(.system(size: 14))
            }
            .foregroundStyle(T3.fgMuted(scheme))
            .padding(.horizontal, 8)
            .frame(height: 28)
        }
        .accessibilityLabel("Permissions: \(permissionLabel)")
    }

    // MARK: - Composer T3

    private var modelLabel: (name: String, effort: String) {
        let raw: String = {
            if let m = store.selectedThread?.modelId, !m.isEmpty { return m }
            let pid = store.selectedThread?.providerInstanceId ?? currentProject?.defaultProviderInstanceId
            if let p = store.providers.first(where: { $0.instanceId == pid }) ?? store.providers.first {
                return p.defaultModel ?? p.label
            }
            return "Opus 5.5"
        }()
        // "claude-sonnet-4-6" -> "Sonnet 4.6" (libellé court de T3, numéros de version joints par un point).
        var words: [String] = []
        for part in raw.split(whereSeparator: { $0 == "-" || $0 == " " }).map(String.init) where part.lowercased() != "claude" {
            if part.allSatisfy(\.isNumber), let last = words.last, last.allSatisfy({ $0.isNumber || $0 == "." }) {
                words[words.count - 1] = last + "." + part
            } else {
                words.append(part.prefix(1).uppercased() + part.dropFirst())
            }
        }
        return (words.isEmpty ? raw : words.joined(separator: " "), "Medium")
    }

    private var fallbackModelId: String? {
        if let m = store.selectedThread?.modelId, !m.isEmpty { return m }
        let pid = store.selectedThread?.providerInstanceId ?? currentProject?.defaultProviderInstanceId
        return (store.providers.first(where: { $0.instanceId == pid }) ?? store.providers.first)?.defaultModel
    }

    private var modelOptions: [MobileModelOption] {
        var all = MobileModelOption.merged(store.providers)
        if let f = fallbackModelId, !all.contains(where: { $0.id == f }) {
            // Modèle du thread absent de la liste : provider du thread (Claude seulement pour un id claude-*),
            // pour que Thinking / Fast ne partent pas vers un autre provider.
            let threadProvider = store.providers.first { $0.instanceId == store.selectedThread?.providerInstanceId }?.label
            let provider = f.lowercased().hasPrefix("claude") ? "Claude" : (threadProvider ?? "Claude")
            all.insert(.init(id: f, label: modelLabel.name, provider: provider), at: 0)
        }
        return all
    }

    private var selectedModelBinding: Binding<String?> {
        Binding(get: { shownModelRaw.isEmpty ? nil : shownModelRaw }, set: {
            selectedModelRaw = $0 ?? ""
            modelPickedFor = MobileComposerSend.pickKey(threadId: store.selectedThreadId)
        })
    }

    /// T3 : dans un thread, le sélecteur montre le modèle du thread tant que l'utilisateur n'en choisit pas un autre.
    private var shownModelRaw: String {
        MobileComposerSend.shownModel(threadId: store.selectedThreadId, threadProvider: store.selectedThread?.providerInstanceId,
                                      threadModel: store.selectedThread?.modelId, preferredModel: selectedModelRaw,
                                      pickedFor: modelPickedFor, providers: store.providers) ?? ""
    }

    private var selectedModelOption: MobileModelOption? {
        shownModelRaw.isEmpty ? nil : modelOptions.first { $0.id == shownModelRaw }
    }

    private var effortTitle: String { (MobileEffort(rawValue: effort) ?? .medium).title }

    /// Puce modèle T3 : "Opus 5.5 Medium" ; le tap ouvre le popover modèle (MobileModelPicker).
    private var modelChip: some View {
        let name = selectedModelOption?.shortLabel ?? modelLabel.name
        let full = selectedModelOption?.label ?? modelLabel.name
        return Button { showModelPicker.toggle() } label: {
            HStack(spacing: 6) {
                MobileProviderLogo(provider: selectedModelOption?.provider ?? "Claude", size: 14)
                Text(name).foregroundStyle(T3.controlFg(scheme))
                Text(effortTitle).foregroundStyle(T3.fgMuted(scheme))
            }
            .font(.system(size: 14))
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(showModelPicker ? T3.pill(scheme) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(full), \(effortTitle) · \(fastModeOn ? "Fast" : "Standard")")
    }

    /// [ios-threads] T3 ThreadDetailScreen `sendBlockedReason`.
    private var sendBlockedReason: String? {
        // [threads-B1] T3 ThreadComposer sendBlockedReason : « Saving… » (message en attente modifié), « Attaching pasted text ».
        if queuedEditSaving { return "Saving…" }
        if store.selectedThreadId == nil, // [threads-B1] T3 setupBlockReason du brouillon
           let r = MobileThreadB1Draft.setupBlockReason(store: store, projectId: draftProjectId ?? embeddedProjectId, submitting: b1Submitting) { return r }
        if uploads.items.contains(where: { $0.filename.hasPrefix("pasted-text") && $0.failed == nil }) { return "Attaching pasted text" }
        guard let id = store.selectedThreadId, MobileThreadMissingWorkspaces.shared.ids.contains(id),
              queuedEdit?.threadId != id else { return nil }
        return "Workspace folder missing"
    }

    private var canSend: Bool {
        sendBlockedReason == nil && (!promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingAttachments.isEmpty
            || (queuedEdit.map { $0.threadId == store.selectedThreadId && !$0.attachments.isEmpty } ?? false))
    }

    /// T3 "Attach files" : envoi au serveur, puis puce dans le composer jusqu'à l'envoi.
    private func openCamera() {
        if UIImagePickerController.isSourceTypeAvailable(.camera),
           AVCaptureDevice.authorizationStatus(for: .video) != .denied {
            showCamera = true
        } else {
            cameraDenied = true
        }
    }

    private func attachPhotos(_ items: [PhotosPickerItem]) async {
        for (i, item) in items.enumerated() {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let type = item.supportedContentTypes.first
            let ext = type?.preferredFilenameExtension ?? "jpg"
            let mime = type?.preferredMIMEType ?? "image/jpeg"
            uploads.start(store: store, filename: "Photo\(i + 1).\(ext)", mime: mime, data: data) { pendingAttachments.append($0) }
        }
    }

    private func attach(_ urls: [URL]) async {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { continue }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            uploads.start(store: store, filename: url.lastPathComponent, mime: mime, data: data) { pendingAttachments.append($0) }
        }
    }

    @ViewBuilder
    private var attachmentChips: some View {
        MobileWave19ContextImportNotice() // [wave19] « Copying context… »
        if !pendingAttachments.isEmpty || !uploads.items.isEmpty || uploads.preparing > 0 || !contextRefs.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(contextRefs, id: \.contextId) { ref in // [ios-screens] puces de contexte
                        HStack(spacing: 4) {
                            ComposerContextChip(reference: ref) {
                                openedContext = MobileScreensContextTarget(reference: ref) { contextRefs.removeAll { $0.contextId == ref.contextId } }
                            }
                            Button { contextRefs.removeAll { $0.contextId == ref.contextId } } label: {
                                T3Icon(name: .x, size: 12, color: T3.fgMuted(scheme))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(ref.record?.displayLabel ?? "context")")
                        }
                        .contextMenu {
                            Button { UIPasteboard.general.string = MobileScreensContextPaste.fragment(contextRefs) } label: {
                                Label("Copy context", systemImage: "doc.on.doc")
                            }
                        }
                    }
                    MobileScreensUploadChips(queue: uploads) { id in
                        uploads.retry(store: store, id: id) { pendingAttachments.append($0) }
                    }
                    ForEach(pendingAttachments, id: \.hashBlake3) { a in
                        HStack(spacing: 4) {
                            Button { openedAttachment = MobileAttachmentItem(asset: a, draft: true) } label: {
                                Text(a.filename).font(.system(size: 12)).lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Open \(a.filename)")
                            Button { pendingAttachments.removeAll { $0 == a } } label: {
                                T3Icon(name: .x, size: 12, color: T3.fgMuted(scheme))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(a.filename)")
                        }
                        .foregroundStyle(T3.fg(scheme))
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(T3.pill(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.top, 12)
        }
    }

    private func sendButton(size: CGFloat) -> some View {
        Button(action: submit) {
            T3Icon(name: .submit, size: 14, color: canSend ? T3.canvas(scheme) : T3.fgMuted(scheme))
                .frame(width: size, height: size)
                .background(canSend ? T3.fg(scheme) : T3.pill(scheme))
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .alert("Approval feedback", isPresented: $approvalFeedbackAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Send approval feedback without attachments or added context.")
        }
        .alert("Message not sent", isPresented: Binding(get: { sendRefusal != nil }, set: { if !$0 { sendRefusal = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(sendRefusal ?? "")
        }
        .alert(sideChatAlert?.title ?? "", isPresented: Binding(get: { sideChatAlert != nil }, set: { if !$0 { sideChatAlert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(sideChatAlert?.message ?? "") // [threads-B] T3 useStartSideChat
        }
        .accessibilityLabel(sendBlockedReason ?? (store.selectedThreadId == nil ? "Submit message" : "Send message"))
        // [ios-screens] T3ComposerEditor.ios.tsx submitTitle : commande clavier matériel "Send Message" (⌘↩).
        .background {
            Button("Send Message", action: submit)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSend)
                .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func fullComposer(newThread: Bool) -> some View {
        VStack(spacing: 0) {
            if !newThread, let tid = store.selectedThreadId {
                MobileThreadAComposerNotices(store: store, threadId: tid, permission: $permission)
            }
            MobileTriggerMenu(controller: triggers, onSelect: acceptTrigger, onViewInstructions: { instructionsPath = $0 })
                .alert("Too many context items", isPresented: $b2ContextAlert) {
                    Button("OK", role: .cancel) {}
                } message: { Text("Remove some context from the draft and try again.") }
            composerBox(newThread: newThread)
        }
    }

    private func acceptTrigger(_ item: ComposerTriggerItem) {
        // [threads-B2] T3 onSelect environment : contexte "environment", plafond COMPOSER_CONTEXT_MAX_RECORDS.
        if let env = MobileThreadB2Environment.selected(item) {
            let record = MobileThreadB2Environment.record(env)
            let attached = contextRefs.contains { $0.contextId == record.contextId }
            if !attached, contextRefs.count >= MobileThreadB2Environment.maxRecords {
                b2ContextAlert = true
                return
            }
            var t = promptText
            triggers.accept(item, text: &t)
            promptText = t
            if !attached { contextRefs.append(.init(contextId: record.contextId, record: record)) }
            return
        }
        var text = promptText
        let cmd = triggers.accept(item, text: &text)
        promptText = text
        guard let cmd else { return }
        switch cmd {
        case .model: showModelPicker = true
        case .settle:
            if let tid = store.selectedThreadId { Task { await store.settleThread(tid, settled: true) } }
        case .clear:
            if let tid = store.selectedThreadId { freshSessionThreads.insert(tid) } else { startDraft(currentProject?.id) }
        case .usageLimits:
            // [ios-threads] T3 openUsageLimits : panneau ou alerte, le brouillon est vidé.
            if let tid = store.selectedThreadId {
                promptText = ""
                Task { await MobileThreadAComposerState.shared.openUsageLimits(store: store, threadId: tid) }
            }
        default: break
        }
    }

    private func composerBox(newThread: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // T3 ReadAloudBar pendant la lecture à voix haute.
            if voice.currentText != nil, !newThread {
                MobileReadAloudBar(voice: voice).padding(.bottom, 6)
            }
            if let tid = store.selectedThreadId, freshSessionThreads.contains(tid) {
                MobileFreshSessionBanner { freshSessionThreads.remove(tid) }
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
            }
            if let q = replyQuote {
                HStack(spacing: 6) {
                    Image(systemName: "arrowshape.turn.up.left").font(.system(size: 11))
                    Button { showQuoteSheet = true } label: { // [ios-screens] ouvre la feuille Quote
                        Text(q.replacingOccurrences(of: "\n", with: " ")).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open quote")
                    Spacer(minLength: 4)
                    Button { replyQuote = nil; replyComment = "" } label: { T3Icon(name: .x, size: 12, color: T3.fgMuted(scheme)) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel reply")
                }
                .font(.system(size: 12))
                .foregroundStyle(T3.fgMuted(scheme))
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(T3.pill(scheme))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Replying to response")
            }
            attachmentChips
            TextField(b1Suggestion ?? "Ask anything. @ files, $ skills, / commands", text: $promptText, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(T3.fg(scheme))
                .lineLimit(1...8)
                .focused($composerFocused)
                .frame(minHeight: 46, alignment: .topLeading)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 8)
                .accessibilityLabel("Message \(store.selectedThread?.title ?? "New thread")")
                .accessibilityHint(promptText.isEmpty && b1Suggestion != nil ? "Space to use" : "") // [threads-B1] T3 placeholderHint
                .onChange(of: promptText) { old, new in b1HandleTextChange(old: old, new: new) }
                .alert("Pasted text is too large for this message", isPresented: Binding(get: { MobileThreadB1ComposerState.shared.tooLargePaste },
                                                                                      set: { MobileThreadB1ComposerState.shared.tooLargePaste = $0 })) {
                    Button("OK", role: .cancel) {}
                } message: { Text("Remove some text or an attachment, then paste again.") } // [threads-B1]
            HStack(spacing: 8) {
                Button { showImporter = true } label: {
                    T3Icon(name: .attach, size: 16, color: T3.fgMuted(scheme)).frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Attach files")
                Spacer(minLength: 4)
                if let tid = store.selectedThreadId { MobileThreadB1CompactControl(store: store, threadId: tid) } // [threads-B1]
                modelChip
                // Dictée T3 : Speech (micro), pilule d'erreur à la place du bouton en cas d'échec.
                // Sans dictée disponible (Settings > Voice), après une erreur : engrenage « Voice » (ComposerDictationButton).
                if !MSGlobalVoice.isAvailable {
                    if let e = dictation.error, e != .noSpeech { MSVoiceSettingsButton(store: store) }
                } else if let err = dictation.error {
                    MobileVoiceErrorPill(error: err, onAction: {
                        if err.action.text == "Settings" {
                            dictation.dismissError()
                            showSettings = true
                        } else {
                            dictation.retry()
                        }
                    }, onDismiss: { dictation.dismissError() })
                } else {
                    Button {
                        composerExpanded = true
                        MSGlobalVoice.shared.toggle(key: voiceKey, label: voiceLabel)
                    } label: {
                        T3Icon(name: .mic, size: 16, color: dictation.recording ? T3.stop : T3.fgMuted(scheme))
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(dictation.recording ? "Stop voice input" : "Start voice input")
                }
                if store.selectedThread?.runState.isWorking == true, let tid = store.selectedThreadId {
                    // T3 iOS : "Stop agent" brouillon vide, sinon Queue / Steer now (appui long : le choix).
                    MobileComposerActionButton(
                        working: true, canSend: canSend,
                        followUp: MobileFollowUp(rawValue: followUpSetting) ?? .queue,
                        onSend: { submit($0) },
                        onStop: { MobileStopState.shared.request(tid); Task { await store.cancelRun(threadId: tid) } },
                        blockedReason: sendBlockedReason // [threads-B1]
                    )
                } else {
                    sendButton(size: 36)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .background(T3.newComposerBg(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(T3.newComposerBorder(scheme), lineWidth: 1))
    }

    /// Composer replié de l'app iOS T3 (ThreadComposer.tsx) : pastille unique
    /// [+ pièce jointe] [Ask anything] [modèle] [micro] [envoi], fond composer-surface.
    private var nativeCompactComposer: some View {
        HStack(spacing: 4) {
            Menu {
                // ComposerAttachmentButton.tsx : caméra, photothèque, fichiers (trois sélecteurs système distincts).
                Button { openCamera() } label: { Label("Take Photo", systemImage: "camera") }
                Button { showPhotoPicker = true } label: { Label("Photo Library", systemImage: "photo") }
                Button { showImporter = true } label: { Label("Choose Files", systemImage: "folder") }
            } label: {
                Image(systemName: "plus").font(.system(size: 20, weight: .regular)).foregroundStyle(T3M.fg)
                    .frame(width: 40, height: 40)
            }
            .accessibilityLabel("Add attachment")
            Button {
                composerExpanded = true
                composerFocused = true
            } label: {
                Text(promptText.isEmpty ? (b1Suggestion ?? "Ask anything") : promptText)
                    .font(.system(size: 16))
                    .foregroundStyle(promptText.isEmpty ? T3M.muted : T3M.fg)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(promptText.isEmpty ? (b1Suggestion ?? "Ask anything") : "Ask anything")
            .accessibilityHint(promptText.isEmpty && b1Suggestion != nil ? "Space to use" : "") // [threads-B1] T3 placeholderHint
            if let tid = store.selectedThreadId { MobileThreadB1CompactControl(store: store, threadId: tid) } // [threads-B1]
            // ComposerModelControl.tsx : logo du fournisseur + chevron, ouvre la feuille "Thread settings".
            Button { showModelPicker = true } label: {
                HStack(spacing: 6) {
                    MobileProviderLogo(provider: shownModelRaw.isEmpty ? (fallbackModelId ?? "claude") : shownModelRaw, size: 18)
                    Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.muted)
                }
                .frame(height: 40).padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(modelControlLabel)
            // ComposerDictationControl.tsx + SendActionButton / Stop agent (MobileThreadComposerControls.swift).
            // T3 ComposerDictationButton : sans dictée disponible, après une erreur, engrenage « Voice ».
            if !MSGlobalVoice.isAvailable {
                if let e = dictation.error, e != .noSpeech { MSVoiceSettingsButton(store: store) }
            } else {
                MobileDictationButton(dictation: dictation) { text in MSGlobalVoice.shared.deliver(text) }
                    .simultaneousGesture(TapGesture().onEnded {
                        if !dictation.recording && !dictation.preparing { MSGlobalVoice.shared.ownerKey = voiceKey; MSGlobalVoice.shared.label = voiceLabel }
                    })
            }
            MobileComposerActionButton(
                working: store.selectedThread?.runState.isWorking == true,
                canSend: canSend,
                followUp: MobileFollowUp(rawValue: followUpSetting) ?? .queue,
                onSend: { submit($0) },
                onStop: {
                    guard let tid = store.selectedThreadId else { return }
                    MobileStopState.shared.request(tid)
                    Task { await store.cancelRun(threadId: tid) }
                },
                blockedReason: sendBlockedReason
            )
        }
        .padding(.leading, 6).padding(.trailing, 6)
        .frame(minHeight: 52)
        .background(T3.hex(0x1A1B1B, 0.9), in: Capsule())
        .overlay(Capsule().stroke(T3M.border, lineWidth: 1))
    }

    /// Composer replié de T3 sur téléphone : "Ask anything..." + envoi, puce modèle dessous ("Expand composer").
    private var compactComposer: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    composerExpanded = true
                    composerFocused = true
                } label: {
                    Text(promptText.isEmpty ? "Ask anything..." : promptText)
                        .font(.system(size: 14))
                        .foregroundStyle(promptText.isEmpty ? T3.fgMuted(scheme) : T3.fg(scheme))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand composer")
                sendButton(size: 32)
            }
            .padding(.leading, 12)
            .padding(.trailing, 12)
            .frame(height: 48)
            modelChip
                .padding(.leading, 7)
                .padding(.bottom, 6)
        }
        .background(T3.newComposerBg(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(T3.newComposerBorder(scheme), lineWidth: 1))
    }

    private func submit() { submit(nil) }

    /// `followUp` : choix du menu "Choose how to send this message" ; nil = réglage Follow-up.
    private func submit(_ followUp: MobileFollowUp?) {
        // [threads-B1] T3 NewTaskDraftScreen : contrôles du brouillon avant tout envoi.
        if store.selectedThreadId == nil,
           let f = MobileThreadB1Draft.sendBlock(attachments: pendingAttachments.count, context: contextRefs,
                                                 environmentId: store.shell?.environment.environmentId,
                                                 environmentLabel: { id in store.peers.first { $0.environmentId == id }?.name }) {
            b1DraftFailure = f
            return
        }
        var text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let q = replyQuote, !text.isEmpty {
            // [ios-screens] T3 serializeAssistantCitation : lien « Assistant quote » (ScreensAssistantCitation.swift).
            let src = quoteSourceItem(q)
            let srcText = src?.kind.text ?? ""
            let start = replyQuoteStart ?? srcText.range(of: q).map { srcText.distance(from: srcText.startIndex, to: $0.lowerBound) } ?? 0
            let ctx = replyQuoteStart.map { MobileThreadB2Quote.context(of: q, in: srcText, start: $0) }
                ?? MobileScreensQuoteSheet.context(of: q, in: srcText)
            let c = AssistantCitation(environmentId: store.shell?.environment.environmentId ?? "local", threadId: store.selectedThreadId ?? "",
                                      messageId: src?.id ?? "", text: q, start: start, prefix: ctx.before, suffix: ctx.after, comment: replyComment)
            text = c.serialized + "\n\n" + text
        }
        replyQuote = nil
        replyComment = ""
        if !contextRefs.isEmpty { // [ios-screens] liens de contexte (ScreensComposerContext.swift)
            let links = contextRefs.map(MobileScreensContextPaste.serialize).joined(separator: "\n")
            text = text.isEmpty ? links : links + "\n\n" + text
            contextRefs = []
        }
        let files = pendingAttachments
        guard !text.isEmpty || !files.isEmpty || queuedEdit?.attachments.isEmpty == false else { return }
        // [threads-B] T3 `/side <question>`: the question starts a side chat (useStartSideChat).
        if let parent = store.selectedThread, let parsed = ComposerBuiltinCommand.parse(text), parsed.command == .side {
            if parsed.argument.isEmpty && files.isEmpty {
                sideChatAlert = .init(title: "Ask a side question", message: "Type the question after /side, then send it.")
                return
            }
            promptText = ""
            pendingAttachments = []
            composerFocused = false
            let mode = permission == "full_access" ? "full_access" : (permission == "supervised" ? "supervised" : parent.runtimeMode)
            let plan = sendPlan(threadId: parent.id, threadProvider: parent.providerInstanceId)
            Task {
                if let f = await MobileThreadBSideChat.start(store: store, parent: parent, question: parsed.argument, attachments: files,
                                                             runtimeMode: mode, provider: plan.provider, model: plan.model) {
                    promptText = text
                    pendingAttachments = files
                    sideChatAlert = f
                }
            }
            return
        }
        // [ios-threads] `/usage-limits` et `/feedback [raison]` ne partent pas comme un tour (T3).
        if files.isEmpty, let tid = store.selectedThreadId, let parsed = ComposerBuiltinCommand.parse(text),
           parsed.command == .usageLimits || parsed.command == .feedback {
            promptText = ""
            composerFocused = false
            if parsed.command == .usageLimits {
                Task { await MobileThreadAComposerState.shared.openUsageLimits(store: store, threadId: tid) }
            } else {
                MobileThreadAComposerState.shared.sendFeedback(store: store, threadId: tid, command: text, reason: parsed.argument)
            }
            return
        }
        // ComposerQueuedEdit : l'envoi enregistre le message en attente modifié au lieu d'envoyer un tour.
        if let e = queuedEdit, e.threadId == store.selectedThreadId, !text.isEmpty || !e.attachments.isEmpty {
            queuedEditSaving = true // [threads-B1] T3 garde le brouillon et montre « Saving… » jusqu'à la réponse
            Task {
                if MobileThreadB1Test.on("FONDATION_TEST_QUEUED_EDIT_SLOW") { try? await Task.sleep(for: .seconds(4)) }
                _ = await store.editQueuedTurn(threadId: e.threadId, runId: e.runId, text: text, keepAttachments: e.keptAttachments)
                queuedEditSaving = false
                queuedEdit = nil
                promptText = ""
                composerExpanded = false
                composerFocused = false
            }
            return
        }
        // [ios-threads] T3 ThreadDetailScreen: a message sent while an approval waits is its feedback
        // (declines the request with this text). Feedback cannot carry attachments.
        if let tid = store.selectedThreadId, let t = store.selectedThread, t.pendingApprovals > 0, t.runState.isAwaitingInput {
            if !files.isEmpty { approvalFeedbackAlert = true; return }
            promptText = ""
            composerExpanded = false
            composerFocused = false
            Task { await store.steerRun(threadId: tid, text: text, declinePending: true) }
            return
        }
        promptText = ""
        pendingAttachments = []
        composerExpanded = false
        composerFocused = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let mode = permission == "full_access" ? "full_access" : (permission == "supervised" ? "supervised" : "auto")
        if let tid = store.selectedThreadId, store.selectedThread?.runState.isWorking == true, files.isEmpty {
            // Tour en cours : Queue (après le tour) ou Steer now (réoriente l'agent), comme T3.
            let action = followUp ?? MobileFollowUp(rawValue: followUpSetting) ?? .queue
            Task {
                if action == .steer {
                    await store.steerRun(threadId: tid, text: text, declinePending: false)
                } else {
                    await store.queueTurn(threadId: tid, text: text)
                }
            }
        } else if let tid = store.selectedThreadId {
            // T3 : le provider du thread gagne, sauf modèle choisi par l'utilisateur pour ce thread (même règle que le Mac).
            let send = sendPlan(threadId: tid, threadProvider: store.selectedThread?.providerInstanceId)
            // [threads-B1] T3 thread outbox : hors ligne, le message attend sur l'appareil (« Pending »).
            if !store.isConnected && files.isEmpty {
                MobileThreadOutbox.shared.enqueue(threadId: tid, text: text, provider: send.provider, model: send.model, runtimeMode: mode)
                return
            }
            let fresh = freshSessionThreads.remove(tid) != nil
            let opts = turnOptions()
            Task {
                if fresh { await store.startFreshSession(threadId: tid) }
                else { await MobileThreadB1ComposerState.shared.compactFirstIfNeeded(store, threadId: tid) } // [threads-B1]
                await store.sendTurn(text: text, threadId: tid, attachments: files, provider: send.provider,
                                     modelId: send.model, runtimeMode: mode, effort: opts.effort, thinking: opts.thinking,
                                     fastMode: opts.fastMode, agent: opts.agent, selects: opts.selects)
                if store.lastSendTurnStatus == 0 && files.isEmpty { // [threads-B1] l'hôte n'a pas répondu
                    MobileThreadOutbox.shared.enqueue(threadId: tid, text: text, provider: send.provider, model: send.model, runtimeMode: mode)
                    return
                }
                // [threads-A] T3 outbox restoreRejectedQueuedMessage: a refused message returns to the composer.
                if let refusal = store.sendTurnFailure {
                    promptText = text
                    sendRefusal = refusal
                }
            }
        } else if let pid = draftProjectId ?? store.shell?.projects.first?.id {
            // Brouillon : provider du modèle choisi s'il est disponible, sinon celui du projet, jamais claude-default d'office.
            let send = sendPlan(threadId: nil, threadProvider: nil, projectId: pid)
            let opts = turnOptions()
            // [threads-A] T3 outbox : hors ligne, le nouveau fil attend dans la liste (« Sends on reconnect »).
            if !store.isConnected && files.isEmpty {
                if MobileThreadB1Test.on("FONDATION_TEST_OUTBOX_SAVE_FAIL") { // [threads-B1] T3 « Could not queue task »
                    promptText = text
                    b1DraftFailure = .init(title: "Could not queue task", message: "The task could not be saved to the outbox.")
                    return
                }
                let draft = MobileDraftContext.shared
                MobilePendingTasks.shared.enqueue(projectId: pid, text: text, provider: send.provider, model: send.model,
                                                  runtimeMode: mode, useWorktree: draft.worktree, baseBranch: draft.baseBranch)
                return
            }
            b1Submitting = true
            Task {
                defer { b1Submitting = false }
                if MobileThreadB1Test.on("FONDATION_TEST_CREATE_SLOW") { try? await Task.sleep(for: .seconds(4)) } // [threads-B1]
                let draft = MobileDraftContext.shared
                let tid = await store.createThread(projectId: pid, title: String(text.prefix(60)), provider: send.provider,
                                                   modelId: send.model, runtimeMode: mode,
                                                   useWorktree: draft.worktree, baseBranch: draft.baseBranch)
                // [threads-B] T3: a refused creation keeps the prompt in the project draft.
                if let failure = store.createThreadFailure {
                    promptText = text
                    creationFailure = failure
                    return
                }
                MobileThreadB1ShareInbox.shared.consume(projectId: pid) // [threads-B1]
                await store.sendTurn(text: text, threadId: tid, attachments: files, runtimeMode: mode,
                                     effort: opts.effort, thinking: opts.thinking, fastMode: opts.fastMode, agent: opts.agent, selects: opts.selects)
            }
        }
    }

    /// Effort et Thinking du tour, même règle que le Mac (TurnModelOptionsPayload, ComposerTurnOptions).
    private func turnOptions() -> (effort: String?, thinking: Bool?, fastMode: Bool?, agent: String?, selects: [String: String]?) {
        let shown = shownModelRaw.isEmpty ? fallbackModelId : shownModelRaw
        let option = modelOptions.first { $0.id == shown }
        let base = MobileComposerSend.turnOptions(effort: effort, thinking: thinking, shownModel: shown,
                                                  shownModelProvider: option?.provider)
        let extra = MobileComposerSend.fastAndAgent(fast: fastModeOn, supportsFast: option?.supportsFast ?? false,
                                                    agentPick: agentPick, agents: option?.agents ?? [])
        return (base.effort, base.thinking, extra.fastMode, extra.agent,
                MobileWave19ModelSelects.values(for: option?.selects ?? [])) // [wave19] descripteurs select
    }

    private func sendPlan(threadId: String?, threadProvider: String?, projectId: String? = nil) -> MobileComposerSend.Plan {
        let project = store.shell?.projects.first { $0.id == (projectId ?? currentProject?.id) }
        return MobileComposerSend.plan(threadId: threadId, threadProvider: threadProvider, preferredModel: selectedModelRaw,
                                       pickedFor: modelPickedFor, projectDefaultProvider: project?.defaultProviderInstanceId,
                                       providers: store.providers)
    }

    // MARK: - Bannières système (T3 : environnement en reconnexion, erreur)

    @State private var dismissedError: String?
    @State private var creationFailure: String? // [threads-B] ThreadCreationFailedCard
    @State private var b1DraftFailure: MobileThreadB1Failure? // [threads-B1] alertes du brouillon
    @State private var b1Submitting = false // [threads-B1] « Starting the thread… »
    @State private var b1ExtraDraftAttachments: [String] = []
    @Environment(\.dismiss) private var b1Dismiss
    @State private var sendRefusal: String? // [threads-A] send_turn refused by the daemon (managed policy)
    @State private var sideChatAlert: MobileThreadBSideChat.Failure? // [threads-B] `/side` alerts

    @ViewBuilder
    private var systemBanners: some View {
        let machine = store.environmentLabel
        // Un état en cache (périmé) n'empêche pas le bandeau : seul un démon qui répond le retire.
        if MobileConnectionPhase.of(store) != .connected && store.hasAttemptedConnection {
            MobileReconnectBanner(machine: machine, detail: store.lastError ?? "") {
                store.retryConnectionNow()
            }
        } else if store.isConnected, let err = store.lastError, err != dismissedError {
            MobileErrorBanner(message: err) { dismissedError = err }
        }
    }

    // MARK: - Thread

    /// Bloc du fil, égalable : son body n'est réévalué que si l'élément, sa sortie ou le pli changent.
    @ViewBuilder
    private func timelineBlock(_ block: TimelineBlock, threadId: String) -> some View {
        switch block {
        case .item(let item):
            if item.kind.type == "handoff" {
                // [threads-B] T3 ThreadHandoffRow "Context handoff".
                MobileThreadBHandoffDivider(store: store, label: "Context handoff",
                                            from: [.init(instanceId: item.kind.fromProvider ?? "", model: nil)],
                                            to: .init(instanceId: item.kind.toProvider ?? "", model: nil))
                    .id(item.id)
            } else {
            MobileTimelineRow(item: item, output: item.kind.commandId.flatMap { store.commandOutputs[$0] }) {
                row(item, threadId: threadId)
            }
            .equatable()
            .id(item.id)
            }
        case .work(_, let items, let dur, let running):
            MobileWorkFoldRow(items: items, durationMs: dur, running: running,
                              outputs: items.compactMap { $0.kind.commandId.flatMap { store.commandOutputs[$0] } }) {
                WorkedForRow(items: items, durationMs: dur, running: running, render: { it in
                    AnyView(row(it, threadId: threadId).id(it.id))
                }, trailing: agentsChip(runId: items.first?.runId, threadId: threadId))
            }
            .equatable()
            .id(block.id)
        case .agents(_, let items):
            // [threads-B] T3 thread-subagent-group (live status from the child threads).
            MobileThreadBSubagentGroup(store: store, items: items, embedded: embedded)
                .id(block.id)
        }
    }

    /// [threads-B] Run fold chip when the run started subagents (T3 ThreadFeed agentsLabel).
    private func agentsChip(runId: String?, threadId: String) -> AnyView? {
        guard let runId, store.currentPage?.items.contains(where: { $0.runId == runId && ($0.kind.type == "subagent" || $0.kind.type == "workflow_opening") }) == true else { return nil }
        return AnyView(MobileThreadBAgentsChip(store: store, threadId: threadId, embedded: embedded))
    }

    @State private var scrollToEndToken = 0

    /// Donnée affichée par un bloc (MobileTimelineCollection) : l'hôte de la ligne ne reçoit une nouvelle vue que si elle change.
    private func timelineToken(_ block: TimelineBlock) -> MobileTimelineToken {
        switch block {
        case .item(let item):
            return MobileTimelineToken(items: [item], outputs: [item.kind.commandId.flatMap { store.commandOutputs[$0] }])
        case .work(_, let items, let dur, let running):
            return MobileTimelineToken(items: items, outputs: items.map { $0.kind.commandId.flatMap { store.commandOutputs[$0] } },
                                       running: running, durationMs: dur)        case .agents(_, let items):
            // Statut vivant lu dans les fils enfants : le jeton change avec eux.
            let live = MobileThreadBAgents.agents(of: items.first?.threadId ?? "", store: store).filter { a in items.contains { $0.id == a.id } }
            return MobileTimelineToken(items: items, outputs: live.map { "\($0.status)|\($0.title)" }, running: live.contains(where: \.live))
        }
    }

    /// Lignes du fil pour la variante UICollectionView : mêmes vues que le LazyVStack, une par id stable.
    private func timelineRows(threadId: String, colWidth: CGFloat) -> MobileTimelineRows {
        guard let page = store.currentPage, page.thread.id == threadId else {
            // [threads-B] T3 OpeningThreadLoadingScreen : message au-dessus du spinner.
            return MobileTimelineRows(rows: [MobileTimelineRowSpec(id: "loading", content: AnyView(VStack(spacing: 12) {
                Text("Opening thread…").font(.system(size: 15)).foregroundStyle(T3M.muted)
                ProgressView()
            }.frame(maxWidth: .infinity).padding(.top, 120)))])
        }
        let machines = mobileTimelineMachines(store)
        let working = TimelineDebug.workingRunId(store.currentPage)
        let retry = store.retryWorkspaceAction
        let loader: @MainActor (AssetRef) async -> URL? = { await store.downloadAssetForPreview($0) }
        func wrap<V: View>(_ v: V) -> AnyView {
            AnyView(v.frame(width: colWidth, alignment: .leading).frame(maxWidth: .infinity)
                .environment(\.timelineMachines, machines)
                .environment(\.timelineWorkingRunId, working)
                .environment(\.timelineRetryWorkspace, retry)
                .environment(\.timelineAssetLoader, loader)
                .environment(\.timelineStore, store))
        }
        var rows: [MobileTimelineRowSpec] = []
        rows.append(.init(id: "header", content: wrap(MobileTimelineHeader(store: store, page: page) { showTerminal = true })))
        let workingRun = page.thread.runState.isWorking ? page.thread.runState.runId : nil
        let gaps = store.timelineGapItemIds
        let blocks = TimelineBlock.cached(page.items, workingRunId: workingRun)
        if page.hasEarlier {
            // T3 ThreadFeedLoadEarlierControl ; la collection garde la ligne du haut à sa place après l'ajout.
            let loading = $loadingEarlier
            rows.append(.init(id: "load-earlier", content: wrap(
                MobileFeedHistoryButton(title: "Load earlier activity", loadingTitle: "Loading earlier activity…",
                                        icon: "chevron.up", loading: loadingEarlier) {
                    MobileEarlierHistory.shared.load(store: store, page: page, anchor: nil, loading: loading)
                })))
        }
        for (i, block) in blocks.enumerated() {
            if let first = block.firstItemId, gaps.contains(first) {
                rows.append(.init(id: "gap-" + block.id, content: wrap(MobileTimelineGapRow(store: store, block: block, items: page.items, threadId: threadId))))
            }
            // Ligne de bloc : un index, sans fermeture par ligne (un fil de 3 000 tours en a 9 000).
            rows.append(.block(block.id, index: i))
            // [threads-B] T3 ThreadMovedDivider after the messages a moved thread brought with it.
            if let arrival = MobileThreadBMoveModel.shared.states[threadId]?.arrival, arrival.afterOrdinal > 0,
               block.lastOrdinalB == arrival.afterOrdinal {
                rows.append(.init(id: "thread-moved", content: wrap(MobileThreadBMovedDivider(store: store, arrival: arrival))))
            }
        }
        rows.append(.init(id: "b2-thinking", content: wrap(MobileThreadB2ThinkingRow(page: page)))) // [threads-B2] IOS-1312
        rows.append(.init(id: "compacting", content: wrap(TimelineCompactingFooter(thread: page.thread))))
        if let settled = page.thread.settledAtMs {
            rows.append(.init(id: "settled", content: wrap(settledFooter(threadId: threadId, settledAtMs: settled))))
        }
        rows.append(.init(id: "background", content: wrap(MobileBackgroundWorkLine(store: store, threadId: threadId, embedded: embedded))))
        // [threads-B] T3 ThreadFeed footer "Context handoff pending": the next send changes the provider.
        let plan = sendPlan(threadId: threadId, threadProvider: page.thread.providerInstanceId)
        if plan.provider != page.thread.providerInstanceId {
            rows.append(.init(id: "handoff-pending", content: wrap(MobileThreadBHandoffDivider(
                store: store, label: "Context handoff pending",
                from: [.init(instanceId: page.thread.providerInstanceId, model: page.thread.modelId)],
                to: .init(instanceId: plan.provider, model: plan.model)))))
        }
        if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }) {
            rows.append(.init(id: "lifecycle", content: wrap(MobileLifecycleLine(store: store, thread: t))))
        }
        // Vue et jeton d'un bloc : fonctions partagées par toutes les lignes, appelées seulement pour les
        // lignes qui ont une vue.
        return MobileTimelineRows(rows: rows,
                                  content: { wrap(timelineBlock(blocks[$0], threadId: threadId)) },
                                  token: { timelineToken(blocks[$0]) })
    }

    /// Message lu à voix haute dans ce fil ("Jump to current" y ramène, IOS-0597). Même recherche que le Mac.
    /// [ios-screens] Message d'où vient la citation du brouillon (dernier message qui la contient).
    private func quoteSourceItem(_ q: String) -> TurnItem? {
        store.currentPage?.items.last { ($0.kind.text ?? "").contains(q) }
    }

    /// [ios-screens] "Go to message" de la feuille Quote : fait défiler le fil jusqu'au message cité.
    private func jumpToQuote(_ q: String) {
        guard let id = quoteSourceItem(q)?.id else { return }
        quoteJumpId = id
        quoteJumpToken += 1
        Task { try? await Task.sleep(for: .seconds(2)); quoteJumpId = nil }
    }

    private func readAloudItemId(threadId: String) -> String? {
        guard let text = voice.currentText, let page = store.currentPage, page.thread.id == threadId else { return nil }
        return page.items.last(where: { $0.kind.text == text })?.id
    }

    private func collectionTimeline(threadId: String, colWidth: CGFloat) -> some View {
        MobileTimelineCollection(model: timelineRows(threadId: threadId, colWidth: colWidth),
                                 scrollToEndToken: scrollToEndToken,
                                 focusId: quoteJumpId ?? readAloudItemId(threadId: threadId),
                                 focusRequest: voice.jumpRequest + quoteJumpToken,
                                 onFocusAway: { away in if voice.awayFromCurrent != away { voice.awayFromCurrent = away } }) { far in
            withAnimation(.easeOut(duration: 0.18)) { showScrollToEnd = far }
        }
        .ignoresSafeArea(.keyboard)
        .overlay(alignment: .bottom) {
            if showScrollToEnd {
                MobileScrollToEndButton { scrollToEndToken += 1 }
                    .padding(.bottom, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
    }

    private func threadView(threadId: String, width: CGFloat) -> some View {
        let colWidth = min(width - 24, 736)
        return VStack(spacing: 0) {
            Group { if MobileTimelineMode.uikit {
                collectionTimeline(threadId: threadId, colWidth: colWidth)
                    .task(id: threadId) { await MobileTimelineMetrics.preloadEarlier(store: store, threadId: threadId) }
            } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if let page = store.currentPage, page.thread.id == threadId {
                            MobileTimelineHeader(store: store, page: page) { showTerminal = true }
                            let workingRun = page.thread.runState.isWorking ? page.thread.runState.runId : nil
                            let gaps = store.timelineGapItemIds
                            let blocks = TimelineBlock.cached(page.items, workingRunId: workingRun)
                            if page.hasEarlier {
                                MobileFeedHistoryButton(title: "Load earlier activity", loadingTitle: "Loading earlier activity…",
                                                        icon: "chevron.up", loading: loadingEarlier) {
                                    MobileEarlierHistory.shared.load(store: store, page: page, anchor: blocks.first?.id,
                                                                     loading: $loadingEarlier)
                                }
                            }
                            ForEach(blocks) { block in
                                // Perf (ios/perf.md §9) : une seule sous-vue par bloc pour le LazyVStack, la ligne
                                // "skipped turns" n'existe que pour les blocs qui en ont une.
                                if let first = block.firstItemId, gaps.contains(first) {
                                    VStack(alignment: .leading, spacing: 18) {
                                        MobileTimelineGapRow(store: store, block: block, items: page.items, threadId: threadId)
                                        timelineBlock(block, threadId: threadId)
                                    }
                                } else {
                                    timelineBlock(block, threadId: threadId)
                                }
                            }
                            MobileThreadB2ThinkingRow(page: page) // [threads-B2] IOS-1312
                            TimelineCompactingFooter(thread: page.thread)
                            if let settled = page.thread.settledAtMs {
                                settledFooter(threadId: threadId, settledAtMs: settled)
                            }
                            MobileBackgroundWorkLine(store: store, threadId: threadId, embedded: embedded)
                            if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }) {
                                MobileLifecycleLine(store: store, thread: t)
                            }
                        } else {
                            ProgressView().frame(maxWidth: .infinity).padding(.top, 120)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(width: colWidth, alignment: .leading)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
                    .environment(\.timelineMachines, mobileTimelineMachines(store))
                    .environment(\.timelineWorkingRunId, TimelineDebug.workingRunId(store.currentPage))
                    .environment(\.timelineRetryWorkspace, store.retryWorkspaceAction)
                    .environment(\.timelineAssetLoader, { await store.downloadAssetForPreview($0) })
                    .environment(\.timelineStore, store)
                }
                .scrollDismissesKeyboard(.interactively)
                .onScrollPhaseChange { old, new in MobileScrollTapGuard.shared.phase(old, new) }
                .onChange(of: store.currentPage?.items.count) { _, _ in
                    if let anchor = MobileEarlierHistory.shared.anchorBlockId {
                        MobileEarlierHistory.shared.anchorBlockId = nil
                        proxy.scrollTo(anchor, anchor: .top)
                    } else {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                // floating-working-control.tsx : "Scroll to end" dès que la fin du fil n'est plus visible.
                .onScrollGeometryChange(for: Bool.self) { g in
                    g.contentSize.height - (g.contentOffset.y + g.containerSize.height) > 240
                } action: { _, far in
                    withAnimation(.easeOut(duration: 0.18)) { showScrollToEnd = far }
                }
                .overlay(alignment: .bottom) {
                    if showScrollToEnd {
                        MobileScrollToEndButton { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
                            .padding(.bottom, 12)
                            .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                }
            }
            } }
            // "Use template" / "Add to chat" : texte ajouté au composer (règle T3 O7 pour les modèles).
            .onReceive(NotificationCenter.default.publisher(for: .fondationAddToChat)) { note in
                guard let text = note.object as? String else { return }
                if text.hasPrefix(ArtifactTemplate.appendMarker) {
                    promptText = ArtifactTemplate.append(String(text.dropFirst(ArtifactTemplate.appendMarker.count)), to: promptText)
                } else {
                    promptText += (promptText.isEmpty || promptText.hasSuffix("\n") ? "" : "\n") + text
                }
                composerExpanded = true
            }
            // T3 iOS onCiteText (ThreadFeed.tsx) : "Cite" du menu de sélection, citation au-dessus du composer.
            .onReceive(NotificationCenter.default.publisher(for: .fondationCiteText)) { note in
                guard let text = note.object as? String, !text.isEmpty else { return }
                // [threads-B2] passage présent plusieurs fois : la feuille choisit l'occurrence.
                if let choices = MobileThreadB2Quote.choices(for: text, in: quoteSourceItem(text)?.kind.text) {
                    quoteChoices = choices
                    return
                }
                replyQuote = text
                replyQuoteStart = nil
                replyComment = ""
                composerExpanded = true
                composerFocused = true
            }
            // fileChipMenu.ts : actions du menu d'un lien de fichier que FondationKit ne sait pas faire seul.
            .onReceive(NotificationCenter.default.publisher(for: .fondationFileLinkCommand)) { note in
                guard let o = note.object as? [String: String], let path = o["path"],
                      let cmd = o["command"].flatMap(FileLinkCommand.init(rawValue:)) else { return }
                let root = store.activeProject?.rootPath ?? ""
                let rel = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
                switch cmd {
                case .copyRelativePath: UIPasteboard.general.string = rel
                case .copyFullPath: UIPasteboard.general.string = path.hasPrefix("/") || root.isEmpty ? path : root + "/" + path
                case .download:
                    // useFileChipShare.ts : télécharge le fichier puis ouvre la feuille de partage système ;
                    // échec = alerte "Could not share file".
                    guard let pid = store.activeProject?.id else { MobileShareSheet.fail(); return }
                    // [threads-B2] T3 useFileChipShare : pas de connexion HTTP = "Reconnect to the environment and try again."
                    guard store.isConnected, !MobileThreadB2Test.on("share-offline") else {
                        MobileShareSheet.fail("Reconnect to the environment and try again."); return
                    }
                    Task {
                        guard let data = await store.readFileData(projectId: pid, path: rel) else { MobileShareSheet.fail(); return }
                        MobileShareSheet.present(data: data, name: (rel as NSString).lastPathComponent)
                    }
                case .openInFileViewer:
                    // [wave19] T3 ThreadFeed « View instructions » / « Open in file viewer » : écran du fichier.
                    MobileWave19FileOpen.open(rel)
                case .addToChat:
                    // [ios-screens] mediaActions.ts « Add to chat » : le média devient une pièce jointe du composer.
                    guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { break }
                    composerExpanded = true
                    Task { await attach([URL(fileURLWithPath: path)]) }
                default: break
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .fondationRemoveFromChat)) { note in
                guard let block = note.object as? String, let r = promptText.range(of: block) else { return }
                promptText.removeSubrange(r)
                promptText = promptText.trimmingCharacters(in: .newlines)
            }
            if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }), t.runState.isPausedLimit { MobileUsageLimitCard(store: store, thread: t).frame(width: colWidth).padding(.bottom, 8) }
            if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }), MobileThreadBChatGptLimit.applies(t) { MobileThreadBChatGptLimitCard(thread: t).frame(width: colWidth).padding(.bottom, 8) } // [threads-B]
            if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }) { MobileStopPill(store: store, thread: t).padding(.bottom, 8) }
            MobileThreadChildInputPill(store: store, threadId: threadId).padding(.bottom, 8) // [ios-threads] T3 ThreadDetailScreen child-input
            MobileThreadAChildApprovals(store: store, threadId: threadId).frame(width: colWidth) // [threads-A] T3 ChildThreadApprovals
            if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }) { MobileThreadGoalPill(store: store, thread: t).padding(.bottom, 8) } // [ios-thread] objectif (MobileThreadGoals.swift)
            MobileScreensThreadPreviewControls(store: store, threadId: threadId).padding(.bottom, 8) // [ios-screens] View browser / View device

            if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }), let n = t.queuedTurns, n > 0, queuedEdit == nil {
                MobileQueuePill(count: Int(n)) { queueSheetThread = threadId }.padding(.bottom, 8)
            }
            if let e = queuedEdit, e.threadId == threadId {
                MobileQueuedEditBanner(saving: queuedEditSaving, attachments: e.attachments,
                                       assetURL: { store.assetURL(hash: $0) },
                                       onRemoveAttachment: { f in queuedEdit?.attachments.removeAll { $0 == f } }) { queuedEdit = nil; promptText = "" }
                    .frame(width: colWidth)
            }
            MobileThreadOutboxRows(threadId: threadId) { m in // [threads-B1] T3 thread outbox (« Pending »)
                if MobileThreadOutbox.shared.take(m.id) != nil { promptText = m.text; composerExpanded = true }
            }
            .frame(width: colWidth)
            .task(id: store.isConnected) {
                await MobileThreadOutbox.shared.flush(store: store)
                if let r = MobileThreadOutbox.shared.rejected.removeValue(forKey: threadId) { promptText = r.text; sendRefusal = r.reason }
            }
            MobileThreadSideChatsRow(store: store, threadId: threadId).frame(width: colWidth) // [ios-threads] T3 ThreadSideChatsRow
            MobileThreadBHandoffCard(store: store, threadId: threadId).frame(width: colWidth) // [threads-B] T3 ThreadHandoffCard
            systemBanners.frame(width: colWidth).padding(.bottom, 8)
            // T3 ReadAloudBar au-dessus du composer replié aussi (le composer déplié l'affiche lui-même).
            if voice.currentText != nil, !(isPad || composerExpanded) {
                MobileReadAloudBar(voice: voice).frame(width: colWidth).padding(.bottom, 6)
            }
            MobileThreadB1ModelUnavailable(store: store, thread: store.shell?.activeThreads.first { $0.id == threadId }) { showModelPicker = true }
                .frame(width: colWidth) // [threads-B1]
            Group {
                if let sub = store.shell?.activeThreads.first(where: { $0.id == threadId }), MobileSubagents.isSubagent(sub) {
                    MobileSubagentBar(store: store, thread: sub, embedded: embedded)
                } else if MobileThreadBMoveModel.shared.departed(threadId) != nil {
                    EmptyView() // [threads-B] a moved thread's copy is read-only (ThreadHandoffCard)
                } else if isPad || composerExpanded {
                    fullComposer(newThread: false)
                } else if embedded {
                    nativeCompactComposer
                } else {
                    compactComposer
                }
            }
            .frame(width: colWidth)
            .task(id: "\(threadId)|\(store.currentPage?.items.count ?? 0)|\(store.selectedThread?.runState.isWorking == true)") {
                await MobileThreadB1ComposerState.shared.loadSuggestion(store, threadId: threadId) // [threads-B1]
            }
            MobileThreadB1OperateDenied(store: store).frame(width: colWidth) // [threads-B1]
                .padding(.bottom, 12)
        }
    }

    // MARK: - [threads-B1] suggestion et collage (T3 ThreadComposer.tsx)

    /// Suggestion du composer vide (T3 offeredPromptSuggestion) : texte fantôme, une espace la prend.
    private var b1Suggestion: String? {
        guard let tid = store.selectedThreadId, promptText.isEmpty || promptText == " " else { return nil }
        return MobileThreadB1ComposerState.shared.suggestion[tid]
    }

    private func dismissDraft() { if embedded { b1Dismiss() } }

    /// [threads-B1] T3 retargetSavedNewTaskDraft : le brouillon gardé suit le projet choisi.
    private func b1PickProject(_ pid: String?) {
        let old = draftProjectId ?? embeddedProjectId
        guard pid != old else { return }
        if MobileThreadB1Test.on("FONDATION_TEST_DRAFT_RETARGET_FAIL") && !promptText.isEmpty {
            b1DraftFailure = .init(title: "Could not change project", message: "Saved drafts could not be loaded. Try again.")
            return
        }
        if let pid, !MobileThreadB1ShareInbox.shared.reserve(projectId: pid) {
            if let f = MobileThreadB1ShareInbox.shared.failure { b1DraftFailure = .init(title: f.title, message: f.message) }
            MobileThreadB1ShareInbox.shared.failure = nil
            return
        }
        if !promptText.isEmpty {
            MobilePendingTasks.shared.saveDraft(projectId: old, text: "")
            MobilePendingTasks.shared.saveDraft(projectId: pid, text: promptText)
        }
        draftProjectId = pid
    }

    private func b1HandleTextChange(old: String, new: String) {
        if old.isEmpty, new == " ", let tid = store.selectedThreadId,
           let s = MobileThreadB1ComposerState.shared.suggestion[tid] {
            promptText = s
            MobileThreadB1ComposerState.shared.suggestion[tid] = nil
            return
        }
        // Collage : grande insertion d'un coup (le champ ne donne pas l'évènement de collage).
        guard new.count > old.count, new.count - old.count >= 1024 else { return }
        let inserted: String = {
            if new.hasPrefix(old) { return String(new.dropFirst(old.count)) }
            if new.hasSuffix(old) { return String(new.dropLast(old.count)) }
            return new
        }()
        let count = pendingAttachments.count + uploads.items.count
        switch MobileThreadB1ComposerState.classifyPaste(inserted: inserted, resultingCount: new.count, attachmentCount: count) {
        case .inline: return
        case .tooLarge:
            promptText = old
            MobileThreadB1ComposerState.shared.tooLargePaste = true
        case .attach(let text):
            promptText = old
            let name = MobileThreadB1ComposerState.pastedFileName(existing: pendingAttachments.map(\.filename) + uploads.items.map(\.filename))
            uploads.start(store: store, filename: name, mime: "text/plain", data: Data(text.utf8)) { pendingAttachments.append($0) }
        }
    }

    private func settledFooter(threadId: String, settledAtMs: Int64) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle").font(.system(size: 12))
            Text("Settled \(T3.relative(settledAtMs)) ago")
            Text("·").accessibilityHidden(true)
            Button("Un-settle") { Task { await store.settleThread(threadId, settled: false) } }
                .buttonStyle(.plain)
                .foregroundStyle(T3.fg(scheme))
        }
        .font(.system(size: 12.5))
        .foregroundStyle(T3.fgMuted(scheme))
    }

    private func row(_ item: TurnItem, threadId: String) -> TurnItemRow {
        TurnItemRow(
            item: item,
            liveCommandOutput: item.kind.commandId.flatMap { store.commandOutputs[$0] },
            callbacks: TurnItemCallbacks(
                onApprove: { reqId, mode, fb in
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    Task { await store.respondApproval(requestId: reqId, mode: mode, feedback: fb) }
                },
                onAnswerQuestion: { reqId, ans in Task { await store.respondUserInput(requestId: reqId, answer: ans) } },
                onSubmitSecret: { reqId, sec, kc in Task { await store.respondSecret(requestId: reqId, secretValue: sec, saveToKeychain: kc) } },
                onApprovePlan: { itemId, ok, fb in Task { await store.approvePlan(itemId: itemId, approved: ok, feedback: fb) } },
                onRollbackCheckpoint: { cpId in Task { await store.rollbackCheckpoint(threadId: threadId, checkpointId: cpId) } },
                // Pile de navigation (comme T3) au lieu d'un changement de sélection sur place, et pas pendant le défilement.
                onOpenChildThread: { cid in MobileSubagents.open(cid, store: store, embedded: embedded) },
                onOpenDiffFile: { _ in rightSurface = .diff; withAnimation { showRightPanel = true } },
                onFetchCommandOutput: { cid in Task { await store.fetchCommandOutput(commandId: cid) } },
                onSpeakText: { txt in voice.speak(txt) },
                onEditFromHere: { req in promptText = req.text; Task { _ = await store.editFromHere(req) } },
                onFork: { id in
                    guard !MobileScrollTapGuard.shared.blocksTap else { return }
                    if let it = store.currentPage?.items.first(where: { $0.id == id }) {
                        Task {
                            // MobileThreadFork : titre "<> fork" et alertes T3 (Could not confirm fork / Fork created).
                            guard await MobileThreadFork.fork(store: store, item: it) != nil else { return }
                            // Le fork devient l'écran du haut de la pile (T3 ouvre le nouveau thread).
                            if embedded, let nid = store.selectedThreadId, nid != threadId {
                                NotificationCenter.default.post(name: .mobileReplaceThread, object: nid)
                            }
                        }
                    }
                },
                onReply: { quote in replyQuote = quote; replyComment = ""; composerExpanded = true; composerFocused = true },
                onRequestAction: { act in Task { await store.respond(to: act, threadId: threadId) } },
                onOpenFile: { path in
                    rightSurface = .files
                    withAnimation { showRightPanel = true }
                    let root = store.activeProject?.rootPath ?? ""
                    let rel = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
                    if let pid = store.activeProject?.id { Task { await store.readFile(projectId: pid, path: rel) } }
                },
                // [ios-threads] Cartes Feedback / Handoff : erreur affichée dans la carte (T3).
                onRequestActionChecked: { act in await store.respondChecked(to: act, threadId: threadId) }
            )
        )
    }

    // MARK: - Navigation

    private func open(thread t: ThreadSummary) {
        draftProjectId = t.projectId
        store.selectedThreadId = t.id
        withAnimation(.easeOut(duration: 0.2)) { showSidebar = false }
    }

    private func startDraft(_ projectId: String?) {
        store.selectedThreadId = nil
        store.currentPage = nil
        draftProjectId = projectId
        promptText = ""
        withAnimation(.easeOut(duration: 0.2)) { showSidebar = false }
    }

    private func openPage(_ p: MobilePage) {
        withAnimation(.easeOut(duration: 0.2)) { showSidebar = false }
        if p == .settings { showSettings = true } else { page = p }
    }

    /// Variables de capture (comme FONDATION_THREAD sur Mac) : FONDATION_THREAD, FONDATION_SIDEBAR=1,
    /// FONDATION_PANEL=right|terminal|details, FONDATION_SURFACE=diff|files|terminal|pr|browser|sideChat.
    private func applyDebugEnvironment() {
        var env = ProcessInfo.processInfo.environment
        for k in ["FONDATION_THREAD", "FONDATION_SIDEBAR", "FONDATION_SURFACE", "FONDATION_PANEL",
                  "FONDATION_COMPOSER_TEXT", "FONDATION_OPEN_MENU", "FONDATION_PROJECT"] {
            if let v = UserDefaults.standard.string(forKey: k) { env[k] = v }
        }
        if let t = env["FONDATION_THREAD"], !embedded { store.selectedThreadId = t }
        if UserDefaults.standard.string(forKey: "FONDATION_QUEUE_SHEET") == "1" {
            queueSheetThread = embeddedThreadId ?? env["FONDATION_THREAD"]
        }
        if env["FONDATION_SIDEBAR"] == "1" { showSidebar = true }
        if let p = env["FONDATION_PROJECT"] { draftProjectId = p }
        if let t = env["FONDATION_COMPOSER_TEXT"] { composerExpanded = true; promptText = t }
        // [ios-screens] FONDATION_COMPOSER_FILL=<n> : brouillon de n caractères (preuve des limites d'envoi).
        if let n = Int(UserDefaults.standard.string(forKey: "FONDATION_COMPOSER_FILL") ?? ""), n > 0 { composerExpanded = true; promptText = String(repeating: "a", count: n) }

        // [ios-screens] FONDATION_TEST_QUOTE : pose une citation dans le brouillon (preuve de la feuille Quote).
        if let q = UserDefaults.standard.string(forKey: "FONDATION_TEST_QUOTE"), !q.isEmpty { replyQuote = q; composerExpanded = true }
        if env["FONDATION_OPEN_MENU"] == "model" { showModelPicker = true }
        if env["FONDATION_OPEN_MENU"] == "attach" {
            Task { try? await Task.sleep(for: .seconds(1)); showImporter = true }
        }
        if let s = env["FONDATION_SURFACE"], let surf = MobileSurface.allCases.first(where: { $0.key == s }) { rightSurface = surf }
        switch env["FONDATION_PANEL"] {
        case "right": showRightPanel = true
        case "terminal": showTerminal = true
        case "details": showDetails = true
        default: break
        }
    }
}

// MARK: - Pages ouvertes depuis le pied de la sidebar

/// Enveloppe Equatable d'une ligne du fil (motif des apps Soma : vues égalables, ids stables).
/// Les rappels de TurnItemRow sont des fermetures non comparables : seule la donnée affichée compte.
struct MobileTimelineRow<Content: View>: View, Equatable {
    let item: TurnItem
    let output: String?
    let content: () -> Content
    nonisolated static func == (a: Self, b: Self) -> Bool { a.item == b.item && a.output == b.output }
    var body: some View { content() }
}

/// Enveloppe Equatable d'un pli "Worked for" : égal tant que ses éléments, leurs sorties et l'état du run ne changent pas.
struct MobileWorkFoldRow<Content: View>: View, Equatable {
    let items: [TurnItem]
    let durationMs: Int64
    let running: Bool
    let outputs: [String]
    let content: () -> Content
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.durationMs == b.durationMs && a.running == b.running && a.items == b.items && a.outputs == b.outputs
    }
    var body: some View { content() }
}

struct MobileIdentifiedPath: Identifiable {
    let path: String
    var id: String { path }
}

enum MobilePage: String, Identifiable {
    case settings, pullRequests, issues, usage
    var id: String { rawValue }
}

extension MobileSurface {
    var key: String {
        switch self {
        case .diff: return "diff"
        case .files: return "files"
        case .terminal: return "terminal"
        case .pr: return "pr"
        case .browser: return "browser"
        case .sideChat: return "sideChat"
        }
    }

    var icon: T3IconName {
        switch self {
        case .diff: return .fileDiff
        case .files: return .files
        case .terminal: return .squareTerminal
        case .pr: return .gitPullRequest
        case .browser: return .globe
        case .sideChat: return .messages
        }
    }

    /// Libellés des surfaces du panneau T3 ("Add panel surface").
    var t3Label: String {
        switch self {
        case .diff: return "Diff"
        case .files: return "Files"
        case .terminal: return "Terminal"
        case .pr: return "Pull request"
        case .browser: return "Browser"
        case .sideChat: return "Side chat"
        }
    }
}

// MARK: - Petits composants

struct MobileIconButton: View {
    @Environment(\.colorScheme) private var scheme
    let icon: T3IconName
    let label: String
    var active = false
    var size: CGFloat = 32
    var restColor: Color?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            T3Icon(name: icon, size: 16, color: active ? T3.fg(scheme) : (restColor ?? T3.fgMuted(scheme)))
                .frame(width: size, height: size)
                .background(active ? T3.pill(scheme) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct MobileProjectBadge: View {
    let name: String
    var size: CGFloat = 14
    var body: some View {
        let tint = MobileProjectIcon.color(for: name)
        Text(MobileProjectIcon.monogram(name))
            .font(.system(size: size * 8.25 / 16, weight: .bold))
            .tracking(-0.3)
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
    }
}

/// Carré pointillé de T3 pour "No project".
struct NoProjectGlyph: View {
    @Environment(\.colorScheme) private var scheme
    var size: CGFloat = 14
    var body: some View {
        RoundedRectangle(cornerRadius: 2.5)
            .stroke(T3.fgMuted(scheme), style: StrokeStyle(lineWidth: 1.2, dash: [2, 2]))
            .frame(width: size - 2, height: size - 2)
            .frame(width: size, height: size)
    }
}


/// Feuille de partage système d'un fichier de l'espace de travail (T3 useFileChipShare.ts, "Save or share").
@MainActor enum MobileShareSheet {
    private static var top: UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.keyWindow?.rootViewController
        while let p = vc?.presentedViewController { vc = p }
        return vc
    }

    static func present(data: Data, name: String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name.isEmpty ? "file" : name)
        do { try data.write(to: url, options: .atomic) } catch { fail(); return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        top?.present(sheet, animated: true)
    }

    static func fail(_ message: String = "The file could not be loaded. Reconnect and try again.") {
        let alert = UIAlertController(title: "Could not share file",
                                      message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        top?.present(alert, animated: true)
    }
}
