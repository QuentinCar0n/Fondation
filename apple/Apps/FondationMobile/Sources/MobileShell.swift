import FondationKit
import SwiftUI
import PhotosUI
import AVFoundation
import UIKit
import UniformTypeIdentifiers

/// Coque iOS calquée sur la mise en page mobile (web, viewport 393 x 852 et iPad 1024 x 1366) :
/// barre d'en-tête 52 pt (toggle sidebar, fil d'Ariane projet / thread, trois toggles de panneau),
/// sidebar en tiroir (téléphone) ou colonne fixe 256 pt (iPad), écran "What should we work on?",
/// composer, panneau droit en tiroir, tiroir terminal et popover "Thread details".
struct MobileShellView: View {
    @Environment(\.colorScheme) private var scheme
    @UIModeSetting private var uiMode // simple or advanced (composer placeholder)
    @Environment(\.mobileBotChrome) private var botChrome // [bots] MobileBotChrome.swift
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: FondationStoreViewModel
    let voice: VoiceController
    /// Coque native (MobileNativeRoot) : écran poussé dans la pile "Chats", sans tiroir ni en-tête web.
    var embeddedThreadId: String? = nil
    var embeddedProjectId: String? = nil
    var embedded = false
    /// Accueil (racine de la pile Chats, MobileHome.swift) : reste l'écran « New chat » même quand un fil
    /// poussé par-dessus devient le fil sélectionné du store (retour par balayage sans flash du fil).
    var homeDraft = false
    /// The home is rebuilt while a chat covers it (issue #13): it must not take the store then (open
    /// thread, page) and does it once it shows again.
    var covered = false
    /// iPhone Chats root (home redesign, 2026-12-19): the recent chats sit above the composer, no tab bar
    /// (the full list shows it). `onOpenRecent` opens one of them.
    var landing = false
    var onOpenRecent: ((String) -> Void)? = nil
    var focusOnArrival: Binding<Bool> = .constant(false)

    /// The chat this screen shows and writes to. The home never has one: while a chat closes over it,
    /// the store still holds that chat (MobileNativeRoot.homeHeld), and the home already draws its own
    /// model, project and words, and sends to a new chat.
    private var openThread: ThreadSummary? { homeDraft ? nil : store.selectedThread }
    private var openThreadId: String? { homeDraft ? nil : store.selectedThreadId }
    private var openPageThread: ThreadSummary? { homeDraft ? nil : store.currentPage?.thread }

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
    @State private var rawAudioHint = false // [w4] « Raw audio » hint
    @State private var showVoiceSettings = false // [w4]
    @State private var searchQuery = ""
    @State private var showSettled = true
    @State private var permission = "auto" // replaced by the thread mode or Settings > Default permissions
    @FocusState private var composerFocused: Bool
    @Environment(\.mobileHomeWindowBottom) private var homeWindowBottom
    @State private var recentsHeight: CGFloat = 0
    @State private var recentsAway = false
    @State private var showImporter = false
    @State private var showPhotoPicker = false
    @State private var showAttachTray = false // plateau "Add to message" (MobileAttachmentTray.swift)
    @State private var showConnectorsSheet = false // menu + > Connectors
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var cameraDenied = false
    private var pendingAttachments: [AssetRef] { get { uploads.files } nonmutating set { uploads.keep(newValue) } }
    @State private var openedAttachment: MobileAttachmentItem?
    /// [ios-screens] Files of the draft and those on their way, kept outside the view: they outlive it (MobileScreensUploads.swift, #25).
    private var uploads: MobileScreensUploadQueue { .of(voiceKey) }
    @State private var composerId = UUID() // which composer is on screen (#25)
    @State private var draftShown = false // its draft was in the field before (claimStore, #18)
    /// "Reply to this response" : puce de citation au-dessus du composer, retirée par "Cancel reply".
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
    /// `/clear` : threads dont le prochain message démarre une session neuve.
    @State private var freshSessionThreads: Set<String> = (ProcessInfo.processInfo.environment["FONDATION_FRESH_SESSION"] ?? UserDefaults.standard.string(forKey: "FONDATION_FRESH_SESSION")).map { Set([$0]) } ?? []
    /// Déclencheurs `@` `$` `/` `#` (logique partagée avec le Mac, MobileComposerLogic.swift).
    @State private var triggers = ComposerTriggerController()
    @State private var dictation = MobileDictation.shared
    /// Brouillon de ce composer pour la dictée globale (MobileSettingsGlobalVoice.swift).
    /// A new chat of the native shell stays its own draft under a chat opened over it: that one has its composer (#18).
    private var voiceKey: String { MobileVoiceKey.key(embeddedThreadId: embeddedThreadId, openThreadId: embedded ? nil : openThreadId, projectId: draftProjectId ?? embeddedProjectId) }
    /// This composer owns the take in progress: only it shows the recording bar (issue #10), from the tap on (#18).
    private var ownsTake: Bool {
        MobileVoiceKey.showsBar(key: voiceKey, owner: MSGlobalVoice.shared.ownerKey,
                                recording: MobileVoiceKey.listens(dictation.session.phase, stopAsked: MSGlobalVoice.shared.stopAsked))
    }
    /// Account of the open thread, shown when its provider has more than one account and the
    /// thread is not on the default one (the main account or the project's default instance), or
    /// when its account was deleted. On the default account the header stays title and project.
    private var threadAccountLabel: String? {
        guard let id = store.selectedThread?.providerInstanceId,
              ProviderAccountLookup.showsBadge(instanceId: id, accounts: store.providerAccounts, providers: store.providers) else { return nil }
        let account = ProviderAccountLookup.account(instanceId: id, in: store.providerAccounts)
        let deleted = ProviderAccountLookup.isDeleted(instanceId: id, providers: store.providers)
        if !deleted, account?.isMain == true || id == currentProject?.defaultProviderInstanceId { return nil }
        return account?.label ?? ProviderAccountLookup.label(instanceId: id, providers: store.providers)
    }

    private var voiceLabel: String { openThread?.title ?? "New chat" }
    @State private var showModelPicker = false
    /// iPhone new chat: the branch sheet, opened from the + menu (the context row left the bar).
    @State private var showDraftBranches = false
    @State private var instructionsPath: String?
    @AppStorage("fondation.mobile.model") private var selectedModelRaw = ""
    /// Thread (ou "draft") pour lequel l'utilisateur a choisi le modèle : seul ce choix change le provider (même règle que sur Mac).
    @State private var modelPickedFor: String?
    /// File d'attente (MobileThreadQueue.swift) : feuille "Queued" ouverte, message en cours d'édition.
    @State private var queueSheetThread: String?
    @State private var queuedEdit: MobileQueuedEdit?
    private var editKey: String? { queuedEdit.map { ComposerDraftStore.editKey($0.runId) } }
    @State private var queuedEditSaving = false
    @State private var approvalFeedbackAlert = false // [ios-threads] ThreadDetailScreen "Approval feedback"
    @AppStorage("fondation.mobile.effort") private var effort = "medium"
    /// Interrupteur "Thinking" (descripteur booléen) des modèles Claude et Cursor.
    @AppStorage("fondation.mobile.thinking") private var thinking = true
    @AppStorage("fondation.mobile.fastMode") private var fastModeOn = false
    /// Settings › Chat › Model label in composer ("full" | "compact" | "icon", vide = défaut de l'appareil).
    @AppStorage(MobileModelPickerPrefs.chipLabel) private var chipLabelRaw = ""
    @AppStorage("fondation.mobile.agent") private var agentPick = ""
    @AppStorage("fondation.mobile.followUp") private var followUpSetting = "queue"
    /// Redraws the timeline when "Tool calls in chat" changes (read by TimelineBlock.cached).
    @AppStorage(MobilePref.toolCalls.key) private var toolCallsSetting = MobileToolCalls.defaultValue

    private var isPad: Bool { sizeClass == .regular }
    /// [ios-screens] Vue partagée iPad : le panneau droit devient un volet inspecteur ancré et réglable.
    private var dockedInspector: Bool { embedded && MobileScreensIPad.split(sizeClass) }
    @AppStorage("fondation.ipad.inspectorWidth") private var inspectorWidth: Double = 380
    private let inspectorThread = MobileScreensInspectorThread.shared // [ios-screens] MobileScreensIPadInspectorThread.swift

    /// The new chat page of the iPhone: no safe area at the bottom, its own room for the keyboard.
    private var ownsBottom: Bool { landing && !isPad }

    // Split in two for the type checker (Xcode 26 on CI times out on one long chain).
    private var bodyCore: some View {
        GeometryReader { geo in
            let w = geo.size.width
            // The new chat page reaches the bottom of the screen and keeps the room of the keyboard itself.
            let homeBottom = ownsBottom
                ? MobileHomeInset.bottom(page: geo.frame(in: .global), keyboard: MobileKeyboard.shared.frame, window: homeWindowBottom ?? geo.safeAreaInsets.bottom) : 0
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    if isPad && showSidebarPinned && !embedded {
                        MobileSidebar(store: store, searchQuery: $searchQuery, showSettled: $showSettled,
                                      isDrawer: false, onToggle: { padSidebarHidden = true },
                                      onOpen: open(thread:), onNewThread: startDraft, onPage: openPage)
                            .frame(width: 256)
                            .overlay(alignment: .trailing) { Rectangle().fill(FStyle.panelDivider(scheme)).frame(width: 1) }
                    }
                    let docked = dockedInspector && showRightPanel
                    mainColumn(width: (isPad && showSidebarPinned && !embedded ? w - 256 : w) - (docked ? inspectorWidth : 0))
                        .padding(.bottom, homeBottom)
                        .animation(MobileMotion.spring, value: showsAttachmentStrip) // the composer and the page above it move together (#25)
                    if docked { // [ios-screens] workspace-inspector-pane.tsx
                        // "Resize detail pane" pour l'inspecteur de fichiers (workspace-inspector-pane.tsx),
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
                            .background(FStyle.canvas(scheme).ignoresSafeArea())
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel("Inspector")
                    }
                }

                // Tiroir sidebar (téléphone) : 12 pt de marge à droite, voile sombre derrière.
                if showSidebar && !isPad {
                    Color.black.opacity(0.45).ignoresSafeArea()
                        .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { showSidebar = false } }
                        .accessibilityLabel("Close sidebar")
                    MobileSidebar(store: store, searchQuery: $searchQuery, showSettled: $showSettled,
                                  isDrawer: true, onToggle: { withAnimation(.easeOut(duration: 0.2)) { showSidebar = false } },
                                  onOpen: open(thread:), onNewThread: startDraft, onPage: openPage)
                        .frame(width: max(0, w - 12))
                        .frame(maxHeight: .infinity)
                        .background(FStyle.sidebarOpaque(scheme).ignoresSafeArea())
                        .overlay(alignment: .trailing) { Rectangle().fill(FStyle.hairline(scheme)).frame(width: 1).ignoresSafeArea() }
                        .transition(.move(edge: .leading))
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Chats")
                }

                // Panneau droit.
                if showRightPanel && !dockedInspector && isPad {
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
                        .background(FStyle.canvas(scheme).ignoresSafeArea())
                        .overlay(alignment: .leading) { Rectangle().fill(FStyle.hairline(scheme)).frame(width: 1).ignoresSafeArea() }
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
        // One source moves the message field: with the system's own room too, the field leapt over the page.
        .ignoresSafeArea(ownsBottom ? .all : [], edges: .bottom)
        .background(FStyle.canvas(scheme).ignoresSafeArea())
        .mobileColorScheme()
        .tint(MStyle.primary)
        // [ios-screens] Fil dans l'inspecteur iPad (MobileScreensIPadInspectorThread.swift).
        .task(id: dockedInspector) {
            inspectorThread.available = dockedInspector
            if dockedInspector && inspectorThread.threadId != nil { showRightPanel = true }
        }
        .onChange(of: inspectorThread.threadId) { _, id in
            if id != nil && dockedInspector { withAnimation(.easeOut(duration: 0.2)) { showRightPanel = true } }
        }
        .onChange(of: showRightPanel) { _, on in if !on && dockedInspector { inspectorThread.threadId = nil } }
        .onDisappear {
            if dockedInspector { inspectorThread.available = false }
            if landing { composerFocused = false }
        }
        .modifier(MobileScreensInspectorThreadFullscreenHost(store: store))
        // Téléphone : le panneau de travail (Files, Diff, …) s'ouvre en plein écran, pas en tiroir à 47 pt du bord.
        .fullScreenCover(isPresented: Binding(get: { showRightPanel && !dockedInspector && !isPad },
                                              set: { if !$0 { showRightPanel = false } })) {
            MobileRightPanel(store: store, surface: $rightSurface, maximized: $rightMaximized,
                             detailsActive: showDetails, terminalActive: showTerminal,
                             onToggleDetails: { showDetails.toggle() },
                             onToggleTerminal: { showRightPanel = false; showTerminal.toggle() },
                             onClose: { showRightPanel = false },
                             onQuote: { promptText += $0 })
                .onChange(of: rightSurface, initial: true) { _, s in
                    // One Changes screen on the iPhone: the panel hands over to it.
                    // Files is what the next opening shows, or the panel would hand over every time.
                    if s == .diff, embeddedThreadId != nil { showRightPanel = false; rightSurface = .files; openReview() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(FStyle.canvas(scheme).ignoresSafeArea())
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Workspace panel")
                .mobileZoomDestination(.preview("panel")) // [motion] le dossier de l'en-tête s'agrandit en panneau
        }
        .sheet(isPresented: $showSettings) {
            MobileSettingsSheet(store: store)
        }
        .sheet(isPresented: Binding(get: { queueSheetThread != nil }, set: { if !$0 { queueSheetThread = nil } })) {
            if let tid = queueSheetThread {
                MobileThreadQueueSheet(store: store, threadId: tid, editingRunId: queuedEdit?.runId) { run in
                    // [w4] Le message rendu au brouillon garde ses pièces jointes, dans la limite.
                    let added = run.attachments.count
                    if pendingAttachments.count + uploads.items.count + added > AttachmentLimits.maxCount {
                        MobileThreadPRLinks.alert("Could not edit message",
                                                  "Remove attachments from the draft before restoring this message. Messages can contain at most \(AttachmentLimits.maxCount) attachments.")
                        return
                    }
                    let edit: @MainActor () -> Void = {
                        queuedEdit = MobileQueuedEdit(threadId: tid, runId: run.runId, originalText: run.text, attachments: run.attachments)
                        promptText = ComposerDraftStore.shared.editText(run.runId, original: run.text) // or an edit cut by a kill (#16)
                        composerExpanded = true
                        composerFocused = true
                    }
                    guard MSGlobalVoice.shared.ownerKey == voiceKey, dictation.session.phase != .idle else { return edit() }
                    Task { // the words being dictated go to the draft of the chat, not to this message (#18)
                        await MobileSendAfterDictation.endOfTake()
                        takeWords()
                        edit()
                    }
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
                        await store.sendTurn(text: "Fix issue #\(issue.number): \(issue.title)", threadId: tid)
                    }
                }
            }
        }
        .modifier(MSGlobalVoiceScreen(key: voiceKey, covered: covered, focused: composerFocused, claim: claimStore, leave: leaveDraft,
                                      focus: claimAgain, move: moveDraft))
        .onAppear {
            if !covered { claimStore() }
            applyDebugEnvironment()
        }
        .onReceive(NotificationCenter.default.publisher(for: MobileComposerInbox.changed)) { _ in takeComposerInbox() }
        // [threads-A] Brouillon d'un nouveau fil gardé sur l'appareil (ligne « Draft » de la liste).
        .modifier(MobileDraftKeeper(key: editKey ?? voiceKey, voiceKey: voiceKey, composer: composerId, text: promptText, attachments: pendingAttachments,
                                    paused: !embedded && openThreadId == nil)) // #16
        .modifier(MobileQuoteKeeper(key: voiceKey, text: $replyQuote, start: $replyQuoteStart, comment: $replyComment))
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
                                       onTerminal: { // [ios-screens] Pousse ThreadTerminal (ThreadRouteScreen.tsx:1142)
                                           if let tid = embeddedThreadId { MobileScreens.push(.terminal(threadId: tid, terminalId: nil)) } else { showTerminal.toggle() }
                                       },
                                       onFiles: { rightSurface = .files; withAnimation(.easeOut(duration: 0.2)) { showRightPanel.toggle() } },
                                       onGit: openReview,
                                       branch: store.selectedThread?.branch ?? "",
                                       gitItems: AnyView(MobileThreadGitMenuItems(store: store, onReview: openReview, isDraft: embeddedThreadId == nil,
                                                                                  draftProjectId: embeddedThreadId == nil ? (draftProjectId ?? embeddedProjectId) : nil)),
                                       projectName: embeddedThreadId == MainChat.threadId ? nil : currentProject?.name, // #28: every project
                                       machine: store.shell?.environment.name ?? (embeddedThreadId != nil ? store.environmentLabel : nil),
                                       working: store.selectedThread?.runState.isWorking == true, connected: store.isConnected,
                                       minimal: !isPad && embeddedThreadId == nil && (homeDraft || store.selectedThreadId == nil),
                                       titleLoading: embeddedThreadId != nil,
                                       runStateKind: store.selectedThread?.runState.kind ?? "",
                                       account: embeddedThreadId == nil ? nil : threadAccountLabel,
                                       menuTop: embeddedThreadId.map { tid in AnyView(MobileThreadMenuTop(
                                           store: store, threadId: tid, modelName: selectedModelOption?.shortLabel ?? modelLabel.name,
                                           onModel: { showModelPicker = true }, permission: $permission)) },
                                       menuBottom: embeddedThreadId.map { tid in AnyView(MobileThreadMenuBottom(store: store, threadId: tid)) }))
        .modifier(MobileThreadMenuDialogs(store: store, threadId: embeddedThreadId)) // [menus] rename and delete from the "…" menu
        .modifier(MobileThreadGitSheets(store: store, onReview: openReview))
        // [ios-screens] Lien localhost d'un message : aperçu WKWebView (useOpenLocalPreview.ts).
        .environment(\.openURL, OpenURLAction { url in
            if MobileThreadB2.openThreadLink(url, store: store) { return .handled } // [threads-B2] Open thread
            guard embedded, MobileLocalPreviewURL.isLocal(url) else { return .systemAction }
            MobileScreens.push(.localPreview(url: url.absoluteString))
            return .handled
        })
        .environment(\.timelineMobileActions, embedded)
        // [threads-B2] portées de la connexion et skills du projet pour les liens d'une réponse.
        .environment(\.timelineCanOperateThread, MobileThreadB2Scopes.shared.canOperateThread)
        .environment(\.questionAnswerField, MobileWave19QuestionAttachmentsHook.field(store: store)) // [wave19] QuestionAttachments
        .environment(\.timelineCommandOutputError, { [store] cid in store.commandOutputErrors[cid] })
        .environment(\.timelineCommandOutputCut, { [store] cid in store.commandOutputIsCut(cid) })
        .task(id: store.baseURL) { await MobileThreadB2Scopes.shared.load(store.baseURL) }
        // The picker starts from the open thread's own mode: the next send never escalates a
        // Supervised thread to Full access (UI audit iOS #2). A new chat starts from Settings >
        // Default permissions, as on the Mac (ComposerThreadModeSync), never from Full access.
        .task(id: "\(store.selectedThread?.id ?? "")|\(store.settings?.defaultRuntimeMode ?? "")") {
            if let mode = store.selectedThread?.runtimeMode { permission = mode }
            else { permission = RuntimeModes.validated(store.settings?.defaultRuntimeMode ?? "auto") }
        }
        .modifier(MobileAppAccessSuggestionHost()) // [parity-w3] suggestAppAccessForRemote
        .task(id: store.baseURL) { await MSManagedPolicy.shared.load(store) } // [parity-w3] pilotes autorisés du sélecteur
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
                // Récents partagés avec le Mac (KV du démon), relus à chaque ouverture.
                // The models too: one the provider has just added shows at once.
                .task { await ModelRecents.shared.sync(store); await store.refreshProviders() }
                .mobileZoomDestination(.threadSettings) // [motion] la puce modèle s'agrandit en feuille
        }
        .mobileAttachmentTraySheet(isPresented: $showAttachTray, compact: !isPad, actions: trayActions)
        .sheet(isPresented: $showConnectorsSheet) {
            NavigationStack {
                MobileConnectorsScreen(store: store).toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showConnectorsSheet = false } label: { MobileRoundGlyph(symbol: "xmark", size: 15, weight: .semibold) }
                            .buttonStyle(.plain).accessibilityLabel("Close")
                    }.withoutGlass()
                }
            }
            .presentationDetents([.large])
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: 10,
                      matching: .any(of: [.images, .videos]))
        .task {
            // [ios-screens] FONDATION_PASTE_PENDING=<n> : n images collées en cours de lecture.
            // [ios-screens] FONDATION_CONTEXT_FIXTURE=1 : un élément de contexte de chaque type dans le brouillon.
            if UserDefaults.standard.string(forKey: "FONDATION_CONTEXT_FIXTURE") == "1" {
                try? await Task.sleep(for: .seconds(0.8))
                contextRefs = MobileScreensContextPaste.fixture(environmentId: store.shell?.environment.environmentId ?? "local", threadId: store.selectedThreadId)
                composerExpanded = true
            }
            if let n = Int(UserDefaults.standard.string(forKey: "FONDATION_PASTE_PENDING") ?? ""), n > 0 {
                let queue = uploads, endless = MobileIncomingSource(filename: "Image1.png", mime: "image/png") { try? await Task.sleep(for: .seconds(600)); return nil }
                Task { await queue.attach(Array(repeating: endless, count: n), store: store) }
                try? await Task.sleep(for: .seconds(0.8))
                composerExpanded = true
            }
            // Test hook for proof runs (private daemon): attaches a small generated PNG through the same
            // upload path as the photo picker, so attachment flows are checkable without the system picker.
            guard UserDefaults.standard.string(forKey: "FONDATION_TEST_ATTACHMENT") == "1", pendingAttachments.isEmpty,
                  let data = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image(actions: { c in
                      UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
                  }).pngData() else { return }
            uploads.start(store: store, filename: "Photo1.png", mime: "image/png", data: data)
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
        // [ios-screens] contexte du brouillon ou d'un message envoyé.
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
        // On the screen, not on the send button: the button is swapped for Stop while the thread
        // works, which hid these alerts (UI audit iOS #4).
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
            Text(sideChatAlert?.message ?? "") // [threads-B] useStartSideChat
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
        .sheet(item: $quoteChoices) { choices in // [threads-B2] « Choose quote source »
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
                Task { await ingest([MobileIncomingFile(filename: "Photo.jpg", mime: "image/jpeg", data: data)]) }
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
        .modifier(MSGlobalVoiceOwner(key: voiceKey, composer: composerId, editing: editKey, text: $promptText))
        .modifier(uploadWaitEdits) // #25
        .onChange(of: promptText) { old, text in
            // [ios-screens] collage de contexte copié.
            if let o = MobileScreensContextPaste.importPasted(previous: old, next: text, existing: contextRefs.count + pendingAttachments.count,
                                                             environmentId: store.shell?.environment.environmentId,
                                                             assetExists: { _ in true }) {
                contextRefs += o.records
                if o.text != text { promptText = o.text }
                if let a = o.alert { contextAlert = MobileScreensContextAlert(title: a.title, message: a.message) }
                let pasted = o.records
                Task { // pièces jointes référencées : lisibles sur cette machine ?
                    // [wave19] « Copying context… » pendant l'import.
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
    /// Chargement de la fenêtre plus ancienne en cours.
    @State private var loadingEarlier = false
    private var showSidebarPinned: Bool { !padSidebarHidden }

    // MARK: - Colonne principale

    @ViewBuilder
    private func mainColumn(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            if !embedded { header(width: width) }
            ZStack(alignment: .bottom) {
                // A pushed thread screen shows its own thread, whatever thread the store has open.
                if !homeDraft, let tid = embeddedThreadId ?? store.selectedThreadId, store.currentPage?.thread.id == tid || store.selectedThread != nil || tid == embeddedThreadId {
                    threadView(threadId: tid, width: width)
                        // E2E contract: the open thread screen, a container that keeps its children queryable.
                        .accessibilityElement(children: .contain)
                        .e2eMarker("fd.thread.view", value: tid)
                } else {
                    newThreadView(width: width)
                }
            }
            .frame(maxHeight: .infinity)
            if showTerminal {
                LiveTerminalView(store: store) { promptText += $0 }
                    .frame(height: 280)
                    .overlay(alignment: .top) { Rectangle().fill(FStyle.hairline(scheme)).frame(height: 1) }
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
                MobileIconButton(icon: .panelList, label: "Toggle chat details panel", active: showDetails) { showDetails.toggle() }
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
        // [threads-B1] ThreadScreenFallback « New thread » (Switching branch..., brouillon sans modèle).
        if embeddedThreadId == nil, b1DraftFallback != nil { return "New chat" }
        if embeddedThreadId == nil { return "New chat" }
        // Offline-first: the cached page or the Settled list name the thread before the daemon answers.
        if let t = (openThread ?? openPageThread)?.title { return t }
        if let tid = embeddedThreadId {
            return (store.settledThreads.first { $0.id == tid } ?? store.archivedThreads.first { $0.id == tid })?.title ?? ""
        }
        return ""
    }

    /// Sous-titre : "<projet> · <machine>".
    private var embeddedSubtitle: String {
        [currentProject?.name, store.shell?.environment.name, MobileThreadOrigin.label(openThread, shell: store.shell)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var currentProject: Project? {
        // Offline-first: the cached page knows the thread's project before the daemon answers.
        if let t = openThread ?? openPageThread { return store.shell?.projects.first { $0.id == t.projectId } }
        // A covered home has not claimed the store yet: its header already names its project (issue #13).
        if let id = draftProjectId ?? (covered ? embeddedProjectId : nil) { return store.shell?.projects.first { $0.id == id } }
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
                .textFont(14)
                .foregroundStyle(FStyle.fgMuted(scheme))
                .lineLimit(1)
                .fixedSize()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New chat in \(currentProject?.name ?? "No project")")
            Text("/").textFont(14).foregroundStyle(FStyle.fgMuted(scheme).opacity(0.6))
            if let t = store.selectedThread ?? store.currentPage?.thread {
                Menu {
                    Button(t.pinned == true ? "Unpin" : "Pin") {
                        Task { await store.updateThread(threadId: t.id, pinned: !(t.pinned == true)) }
                    }
                    Button(t.settledAtMs == nil ? "Settle" : "Un-settle") {
                        Task { await store.settleThread(t.id, settled: t.settledAtMs == nil) }
                    }
                    Button("Copy chat ID") { UIPasteboard.general.string = t.id }
                } label: {
                    Text(t.title)
                        .textFont(14, weight: .medium)
                        .foregroundStyle(FStyle.fg(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .accessibilityLabel("Chat actions for \(t.title)")
                .accessibilityIdentifier("fd.thread.menu") // E2E contract
            } else {
                Text("New chat")
                    .textFont(14, weight: .medium)
                    .foregroundStyle(FStyle.fg(scheme))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }

    /// "Review changes" du menu Git : panneau diff (comme l'ancien bouton Git).
    private func openReview() {
        // [ios-screens] Pousse ThreadReview (ReviewSheet.tsx) depuis Git controls / GitOverview.
        if embedded, let tid = embeddedThreadId { MobileScreens.push(.review(threadId: tid)); return }
        rightSurface = .diff
        withAnimation(.easeOut(duration: 0.2)) { showRightPanel = true }
    }

    // MARK: - Nouveau thread

    /// [threads-B1] Écran de repli du brouillon.
    private enum B1DraftFallback { case switching, noModel }
    private var b1DraftFallback: B1DraftFallback? {
        if let p = MobileThreadB1BranchCheckout.shared.pending, p.projectId == (draftProjectId ?? embeddedProjectId) { return .switching }
        if MobileThreadB1NoModelDraft.applies(store) { return .noModel }
        return nil
    }

    /// Text a PR action left for this screen (MobileComposerInbox), appended to the draft.
    private func takeComposerInbox() {
        guard embedded, MSGlobalVoice.shared.shows(voiceKey, composerId) else { return } // else its draft is not back yet (#18)
        let pid = embeddedThreadId == nil ? (draftProjectId ?? embeddedProjectId) : nil
        let action = MobileComposerInbox.takeAction(threadId: embeddedThreadId, projectId: pid)
        let text = MobileComposerInbox.take(threadId: embeddedThreadId, projectId: pid)
        if let text {
            // The Chats ask bar sends its own words: they replace a saved draft instead of joining it.
            promptText = action == .send ? text : MobileComposerInbox.appending(text, to: promptText)
            composerExpanded = true
        }
        guard let action else { return }
        // After the push settles: the draft screen has taken its project and cleared the selected thread.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            switch action {
            case .send: if !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { submit() }
            case .model: showModelPicker = true
            case .attach: showAttachTray = true
            case .dictate: dictate()
            }
        }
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
                    // Names the machine of an attached thread from another environment: linked machines.
                    if store.peers.isEmpty, let (d, _) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/peers")),
                       let list = try? JSONDecoder().decode([PeerLink].self, from: d) { store.peers = list }
                    await MobileThreadB1ShareInbox.shared.importInto(projectId: draftProjectId ?? embeddedProjectId, store: store,
                                                                    existingCount: pendingAttachments.count + uploads.items.count,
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

    @ViewBuilder
    private func b1NewThreadContent(width: CGFloat) -> some View {
        if isPad { padNewThreadContent(width: width) } else { phoneNewThreadContent(width: width) }
    }

    /// iPhone new chat screen: the greeting, then at the bottom the recent chats (Chats root only) and the
    /// composer with its four controls (+, model, mic, send). Project, computer and branch live in +.
    private func phoneNewThreadContent(width: CGFloat) -> some View {
        // max(0, …): the first layout pass can measure 0 pt, and a negative frame warns at runtime.
        let colWidth = max(0, width - 24)
        let pid = draftProjectId ?? embeddedProjectId
        let showsGitRow = currentProject != nil && store.gitStatus?.isRepo != false
        return VStack(spacing: 0) {
            Spacer(minLength: 16)
            // Long press on the greeting: Relaunch Mac app / Restart service, as on the connection
            // line it replaced (a calm connection draws nothing on the home since 2026-12-19).
            // It leaves the page to the message with the first letter.
            ZStack {
                if promptText.isEmpty { MobileNewChatHero().mobileHostActionsHook(store: store).transition(.mobileSoftFade) }
            }
            .animation(MobileMotion.fade, value: promptText.isEmpty)
            // Mac status before typing: the app's one connection capsule, only when the Mac is not
            // connected (or just came back). Its only place on this screen.
            MobileConnectionPresenceView(store: store, context: .home)
                .mobileHostActionsHook(store: store) // Relaunch Mac app / Restart service (MobileHostRelaunch.swift)
                .frame(width: colWidth).padding(.top, 2)
            MobileThreadB2CloneBanner(store: store, projectId: currentProject?.id, projectName: currentProject?.name)
                .frame(width: colWidth)
            if MobileThreadB1ShareInbox.shared.unavailableFor == pid, pid != nil {
                Text("The shared content is no longer in the inbox. You can continue editing this draft.") // [threads-B1]
                    .textFont(13).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    .frame(width: colWidth).padding(.top, 8)
            }
            if let p = currentProject {
                MobileThreadB1CloneBanner(store: store, project: p) { b1PickProject(nil); dismissDraft() }
                    .frame(width: colWidth).padding(.top, 8)
            }
            Spacer(minLength: 16)
            errorBanner.frame(width: colWidth).padding(.bottom, 8)
            if landing {
                // Chats root: the recent chats above the composer, out of the way while typing. They fade
                // first and give their room back with the keyboard, so the greeting moves once.
                let away = composerFocused || focusOnArrival.wrappedValue, keyboardUp = MobileKeyboard.shared.frame.height > 0
                ZStack(alignment: .bottom) {
                    if !recentsAway {
                        MobileHomeRecents(store: store) { onOpenRecent?($0) }
                            .frame(width: width)
                            .padding(.bottom, 10)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if !keyboardUp { recentsHeight = $0 } }
                            .frame(height: keyboardUp ? 0 : nil, alignment: .bottom)
                            .transition(.mobileSoftFade)
                    } else {
                        // Their room goes and comes with the keyboard. With a hardware keyboard nothing moves.
                        Color.clear.frame(height: keyboardUp ? 0 : recentsHeight)
                    }
                }
                // Not `.animation(value:)`: the focus changes inside a system update without animations. On the way
                // back the rows wait for the composer to have passed over their place.
                .onChange(of: away, initial: true) { _, away in
                    withAnimation(away ? MobileMotion.fade : MobileMotion.fade.delay(0.15)) { recentsAway = away }
                }
            } else {
                // A thread that needs you or works: "Continue" above the composer (MobileHomeContinueCard.swift).
                MobileHomeContinueCard(store: store).frame(width: colWidth).padding(.bottom, 2)
            }
            // Home redesign 2026-12-19: no context row above the composer. Project, computer and branch
            // are chosen in the + menu (composerPlusExtras); the branch data still loads here.
            Color.clear.frame(height: 0)
                .modifier(MobileDraftContextLoader(store: store, project: showsGitRow ? currentProject : nil,
                                                   showBranches: $showDraftBranches))
            Group {
                // Composer iPhone à deux niveaux (style app Claude) : champ arrondi en haut, rangée d'accessoires dessous.
                fullComposer(newThread: true)
            }
            .frame(width: colWidth)
            .mobileKeyboardDismissOutside() // a tap or a drag down on the page gives the keyboard back (#24)
            // [motion] A chat opened from the home grows out of this composer (MobileComposerZoom).
            .background {
                if landing {
                    MobileComposerZoomAnchor(role: .home).mobileZoomSource(.homeComposer, cornerRadius: 26).accessibilityHidden(true)
                }
            }
            .padding(.bottom, 8)
            .background {
                if focusOnArrival.wrappedValue {
                    MobileComposerArrival {
                        guard focusOnArrival.wrappedValue else { return }
                        composerFocused = true
                        focusOnArrival.wrappedValue = false
                    }
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .animation(MobileMotion.snappy, value: showsGitRow)
        // The project of a new chat: its icon in the header, which opens the picker (owner review
        // 2026-12-20). The + menu no longer holds it on iPhone.
        .toolbar {
            if embeddedThreadId == nil && openThreadId == nil && !store.userProjects.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    MobileNewChatProjectButton(project: currentProject, projects: store.userProjects) { b1PickProject($0) }
                }.withoutGlass()
            }
        }
    }

    private func padNewThreadContent(width: CGFloat) -> some View {
        let colWidth = max(0, min(width - 24, 736))
        return VStack(spacing: 0) {
            Spacer()
            // Same home hero as the iPhone (mark and serif greeting).
            MobileNewChatHero()
                .padding(.bottom, 8)
            Menu {
                Button("No project") { b1PickProject(nil) }
                ForEach(store.userProjects) { p in
                    Button(p.name) { b1PickProject(p.id) }
                }
            } label: {
                Text(currentProject?.name ?? "No project")
                    .textFont(14, weight: .medium)
                    .foregroundStyle(FStyle.fg(scheme))
            }
            .frame(minHeight: 24)
            .padding(.bottom, 16)
            // [threads-B2] Clone en arrière-plan du projet choisi.
            MobileThreadB2CloneBanner(store: store, projectId: currentProject?.id, projectName: currentProject?.name)
                .frame(width: colWidth)
            if MobileThreadB1ShareInbox.shared.unavailableFor == (draftProjectId ?? embeddedProjectId), draftProjectId ?? embeddedProjectId != nil {
                Text("The shared content is no longer in the inbox. You can continue editing this draft.") // [threads-B1]
                    .textFont(13).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    .frame(width: colWidth).padding(.bottom, 8)
            }
            if let p = currentProject { // [threads-B1] ProjectCloneBanner
                MobileThreadB1CloneBanner(store: store, project: p) { b1PickProject(nil); dismissDraft() }
                    .frame(width: colWidth).padding(.bottom, 8)
            }
            fullComposer(newThread: true)
                .frame(width: colWidth)
                .mobileKeyboardDismissOutside()
            // Project / Current checkout ou New worktree / Branch (MobileThreadDraftContext.swift).
            MobileDraftContextRow(store: store, project: currentProject, onPickProject: { b1PickProject($0) })
                .frame(width: colWidth, alignment: .leading)
            systemBanners.frame(width: colWidth).padding(.top, 8)
            Spacer()
            Spacer().frame(height: 120)
        }
        .frame(maxWidth: .infinity)
    }

    private var modelControlLabel: String {
        let raw = shownModelRaw.isEmpty ? (fallbackModelId ?? "") : shownModelRaw
        let option = modelOptions.first { $0.id == raw }
        let label = option?.label ?? raw
        let effortTitle = MobileEffort(rawValue: effort)?.title ?? "Medium"
        // ComposerModelControl.tsx : "Choose model" quand aucun modèle n'est connu ; compte nommé s'il a un badge.
        let account = option.flatMap { $0.appearance.showsBadge ? $0.groupName : nil }
        return ["Model and reasoning settings", label.isEmpty ? "Choose model" : label, account, effortTitle].compactMap { $0 }.joined(separator: ", ")
    }

    private var permissionLabel: String {
        switch permission {
        case "supervised": return "Supervised"
        case "auto_accept_edits": return "Auto-accept edits"
        case "full_access": return "Full access"
        default: return "Auto"
        }
    }

    // MARK: - Composer

    private var modelLabel: (name: String, effort: String) {
        let raw: String = {
            if let m = openThread?.modelId, !m.isEmpty { return m }
            let pid = openThread?.providerInstanceId ?? currentProject?.defaultProviderInstanceId
            if let p = store.providers.first(where: { $0.instanceId == pid }) ?? store.providers.first {
                return p.defaultModel ?? p.label
            }
            return "Opus 5.6"
        }()
        // "claude-sonnet-4-6" -> "Sonnet 4.6" (libellé court, numéros de version joints par un point).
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
        if let m = openThread?.modelId, !m.isEmpty { return m }
        let pid = openThread?.providerInstanceId ?? currentProject?.defaultProviderInstanceId
        return (store.providers.first(where: { $0.instanceId == pid }) ?? store.providers.first)?.defaultModel
    }

    private var modelOptions: [MobileModelOption] {
        var all = MobileModelOption.merged(store.providers)
        if let f = fallbackModelId, !all.contains(where: { $0.id == f }) {
            // Modèle du thread absent de la liste : provider du thread (Claude seulement pour un id claude-*),
            // pour que Thinking / Fast ne partent pas vers un autre provider.
            let threadProvider = store.providers.first { $0.instanceId == openThread?.providerInstanceId }?.label
            let provider = f.lowercased().hasPrefix("claude") ? "Claude" : (threadProvider ?? "Claude")
            var gone = MobileModelOption(id: f, label: modelLabel.name, provider: provider)
            gone.unavailable = true // [w4] isUnavailable
            all.insert(gone, at: 0)
        }
        return all
    }

    private var selectedModelBinding: Binding<String?> {
        Binding(get: { shownModelRaw.isEmpty ? nil : shownModelRaw }, set: {
            selectedModelRaw = $0 ?? ""
            modelPickedFor = MobileComposerSend.pickKey(threadId: openThreadId)
        })
    }

    /// Dans un thread, le sélecteur montre le modèle du thread tant que l'utilisateur n'en choisit pas un autre.
    private var shownModelRaw: String {
        MobileComposerSend.shownModel(threadId: openThreadId, threadProvider: openThread?.providerInstanceId,
                                      threadModel: openThread?.modelId, preferredModel: selectedModelRaw,
                                      pickedFor: modelPickedFor, providers: store.providers) ?? ""
    }

    private var selectedModelOption: MobileModelOption? {
        shownModelRaw.isEmpty ? nil : modelOptions.first { $0.id == shownModelRaw }
    }

    private var effortTitle: String { (MobileEffort(rawValue: effort) ?? .medium).title }

    /// Puce modèle : "Opus 5.5 Medium" ; le tap ouvre le popover modèle (MobileModelPicker).
    private var modelChip: some View {
        let name = selectedModelOption?.shortLabel ?? modelLabel.name
        let full = selectedModelOption?.label ?? modelLabel.name
        return Button { showModelPicker.toggle() } label: {
            let label = MobileModelPickerPrefs.resolvedChipLabel(chipLabelRaw)
            HStack(spacing: 6) {
                MobileOptionLogo(option: selectedModelOption, size: 14)
                    .overlay(alignment: .topTrailing) {
                        if label == "icon" { MobileEffortDot(effort: effort, size: 6).offset(x: 2, y: -2) }
                    }
                if label != "icon" { Text(name).foregroundStyle(FStyle.controlFg(scheme)) }
                if label == "full" { Text(effortTitle).foregroundStyle(FStyle.fgMuted(scheme)) }
            }
            .textFont(14)
            .padding(.horizontal, 8)
            .frame(minHeight: 28)
            .background(showModelPicker ? FStyle.pill(scheme) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(full), \(effortTitle) · \(fastModeOn ? "Fast" : "Standard")")
        .e2eMarker("fd.composer.model", value: composerProviderInstanceId) // E2E contract
    }

    /// [ios-threads] ThreadDetailScreen `sendBlockedReason`.
    private var sendBlockedReason: String? {
        // [threads-B1] « Saving… » (message en attente modifié).
        if queuedEditSaving { return "Saving…" }
        if openThreadId == nil, // [threads-B1] setupBlockReason du brouillon
           let r = MobileThreadB1Draft.setupBlockReason(store: store, projectId: draftProjectId ?? embeddedProjectId, submitting: false) { return r }
        guard let id = openThreadId, MobileThreadMissingWorkspaces.shared.ids.contains(id),
              queuedEdit?.threadId != id else { return nil }
        return "Workspace folder missing"
    }

    private var canSend: Bool {
        sendBlockedReason == nil && (!promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingAttachments.isEmpty || uploads.busy
            || (queuedEdit.map { $0.threadId == openThreadId && !$0.attachments.isEmpty } ?? false))
    }

    /// "Attach files" : envoi au serveur, puis puce dans le composer jusqu'à l'envoi.
    private func openCamera() {
        if UIImagePickerController.isSourceTypeAvailable(.camera),
           AVCaptureDevice.authorizationStatus(for: .video) != .denied {
            showCamera = true
        } else {
            cameraDenied = true
        }
    }

    private func attachPhotos(_ items: [PhotosPickerItem]) async {
        await uploads.attach(MobileAttachmentIntake.sources(photos: items), store: store)
    }

    private func attach(_ urls: [URL]) async {
        await uploads.attach(MobileAttachmentIntake.sources(urls: urls), store: store)
    }

    /// Entrée unique des pièces jointes (plateau, caméra, fichiers, dépôt, collage), `uploads.attach` : une place
    /// par fichier, normalisation des images, limites (avis en ligne), puis envoi au daemon avec progression.
    private func ingest(_ files: [MobileIncomingFile]) async {
        await uploads.attach(MobileAttachmentIntake.sources(files: files), store: store)
    }

    private func ingest(providers: [NSItemProvider]) {
        let queue = uploads, sources = MobileAttachmentIntake.sources(providers: providers)
        Task { await queue.attach(sources, store: store) }
    }

    /// Actions du plateau "Add to message".
    private var trayActions: MobileAttachmentTrayActions {
        MobileAttachmentTrayActions(
            room: max(0, AttachmentLimits.maxCount - pendingAttachments.count - uploads.items.count),
            onAssets: { assets in Task { await uploads.attach(MobileAttachmentIntake.sources(assets: assets), store: store) } },
            onCamera: { openCamera() },
            onLibrary: { showPhotoPicker = true },
            onFiles: { showImporter = true },
            onPaste: { Task { await uploads.attach(MobileAttachmentIntake.pasteboardSources(), store: store) } },
            onConnectors: { showConnectorsSheet = true },
            // « $ » ouvre l'autocomplétion des skills du composer.
            onSkills: {
                if !promptText.isEmpty && !promptText.hasSuffix(" ") && !promptText.hasSuffix("\n") { promptText += " " }
                promptText += "$"
                composerExpanded = true
                composerFocused = true
            })
    }

    private var showsAttachmentStrip: Bool {
        !pendingAttachments.isEmpty || !uploads.items.isEmpty || !contextRefs.isEmpty
    }

    @ViewBuilder
    private var attachmentChips: some View {
        MobileWave19ContextImportNotice() // [wave19] « Copying context… »
        MobileAttachmentNoticeView()
        if showsAttachmentStrip {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(contextRefs, id: \.contextId) { ref in // [ios-screens] puces de contexte
                        HStack(spacing: 4) {
                            ComposerContextChip(reference: ref) {
                                openedContext = MobileScreensContextTarget(reference: ref) { contextRefs.removeAll { $0.contextId == ref.contextId } }
                            }
                            Button { contextRefs.removeAll { $0.contextId == ref.contextId } } label: {
                                FIcon(name: .x, size: 12, color: FStyle.fgMuted(scheme))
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
                    // Vignettes, cartes de documents, progression et aperçu (MobileAttachmentTray.swift).
                    MobileAttachmentChipRow(store: store, queue: uploads)
                }
                .padding(.horizontal, 16)
            }
            .defaultScrollAnchor(.trailing, for: .sizeChanges) // la puce ajoutée reste visible
            .padding(.top, 6)
            .transition(MobileAttachmentChipRow.strip)
        }
    }

    private func sendButton(size: CGFloat) -> some View {
        Button(action: submit) {
            // Accent quand l'envoi est possible (action principale), disque neutre et flèche atténuée sinon.
            Image(systemName: "arrow.up")
                .glyphFont(16, weight: .semibold)
                .foregroundStyle(canSend ? (isPad ? FStyle.canvas(scheme) : MStyle.onPrimary) : MStyle.muted.opacity(0.55))
                .scaleEffect(canSend ? 1 : 0.85) // the arrow grows into its disc with the first letter
                .frame(width: size, height: size)
                .background(canSend ? (isPad ? FStyle.fg(scheme) : MStyle.primary) : MStyle.fg.opacity(0.08), in: Circle())
                .frame(width: max(size, 44), height: max(size, 44))
                .contentShape(Circle())
                .animation(MobileMotion.snappy, value: canSend)
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        // [ios-screens] Composer submit title: hardware keyboard command (⌘↩) on the
        // send button itself. A hidden duplicate button stayed visible to VoiceOver as a clipped,
        // zero-contrast "Send Message" element (XCUITest audit, E2E G3).
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityLabel(sendBlockedReason ?? (openThreadId == nil ? "Submit message" : "Send message"))
        .accessibilityIdentifier("fd.composer.send") // E2E contract
    }

    /// A chat whose bottom bar is not the message field (the branches of the thread's `bottom`): what
    /// sits in the field elsewhere (the usage limit) shows on its own there.
    private func hasNoMessageField(_ t: ThreadSummary) -> Bool {
        MobileSubagents.isSubagent(t) || MobileThreadBMoveModel.shared.departed(t.id) != nil
            || BotRoomState.shared.room?.isRoom(threadId: t.id) == true || store.isThreadArchived(t.id)
    }

    private func fullComposer(newThread: Bool) -> some View {
        VStack(spacing: 0) {
            if !newThread, let tid = openThreadId {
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
        // [threads-B2] onSelect environment : contexte "environment", plafond COMPOSER_CONTEXT_MAX_RECORDS.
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
            if let tid = openThreadId {
                // [bots] A bot's home thread cannot be settled: the daemon's refusal is shown.
                if MobileBotsData.homeThreadIds(store).contains(tid) {
                    Task {
                        if let msg = await store.settleThreadReporting(tid, settled: true) { MobileThreadPRLinks.alert("Could not settle the chat", msg) }
                    }
                } else {
                    Task { await store.settleThread(tid, settled: true) }
                }
            }
        case .clear:
            if let tid = openThreadId { freshSessionThreads.insert(tid) } else { startDraft(currentProject?.id) }
        case .usageLimits:
            // [ios-threads] Panneau ou alerte, le brouillon est vidé.
            if let tid = openThreadId {
                promptText = ""
                Task { await MobileThreadAComposerState.shared.openUsageLimits(store: store, threadId: tid) }
            }
        default: break
        }
    }

    /// Compositeur : chaque partie est une struct non générique (MobileComposerHeader, …PromptField,
    /// …AttachControl, …VoiceControl, …SendControl). Le type de vue reste peu profond : un seul
    /// `some View` imbriqué ici faisait déborder la pile pendant la résolution des métadonnées de
    /// type au lancement sur iPhone (8 SIGSEGV, ~290 frames sous composerBox).
    private func composerBox(newThread: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !newThread, let t = openThread, t.runState.isPausedLimit {
                UsageLimitCard(store: store, thread: t, attached: true).id(t.id).transition(.opacity)
            }
            MobileComposerHeader(
                voice: voice,
                showsReadAloud: voice.currentText != nil && !newThread && (isPad || composerExpanded), // ReadAloudBar inside only when expanded or on iPad; otherwise the one above the composer shows (never both).
                freshSessionThreadId: openThreadId.flatMap { freshSessionThreads.contains($0) ? $0 : nil },
                onDismissFreshSession: { freshSessionThreads.remove($0) },
                quote: replyQuote,
                onOpenQuote: { showQuoteSheet = true }, // [ios-screens] ouvre la feuille Quote
                onCancelQuote: { replyQuote = nil; replyComment = "" })
            attachmentChips
            MobileComposerPromptField(
                placeholder: b1Suggestion ?? composerPlaceholder, text: $promptText, focused: $composerFocused, isPad: isPad,
                label: "Message \(openThread?.title ?? "New chat")",
                hint: promptText.isEmpty && b1Suggestion != nil ? "Space to use" : "", // [threads-B1] placeholderHint
                onTextChange: { old, new in b1HandleTextChange(old: old, new: new) },
                onReturnSend: { guard canSend else { return false }; submit(); return true })
                .modifier(MobileFollowUpQuestion(isPresented: $askFollowUp) { submit($0) })
            // Rangée d'accessoires : contrôles de 44 pt à 4 pt du bord (rayon 22 dans un coin de 26 : concentrique).
            // iPhone pendant la dictée (style app Claude) : [X] [forme d'onde] [stop] [envoyer].
            // A risky mode (Full access) stays visible as one quiet line, the chip itself left the row.
            if !ownsTake && isPad { MobilePermissionNote(permission: $permission) }
            composerAccessoryRow
        }
        .animation(MobileMotion.snappy, value: ownsTake)
        .animation(MobileMotion.snappy, value: MobileDictationNote.now(voiceKey, store)) // the line above the row (#18)
        .animation(MobileMotion.snappy, value: openThread?.runState.isPausedLimit)
        .mobileComposerGlass(RoundedRectangle(cornerRadius: isPad ? 20 : 26, style: .continuous),
                             fallback: FStyle.newComposerBg(scheme), border: FStyle.newComposerBorder(scheme))
        .mobileAttachmentDrop(cornerRadius: isPad ? 20 : 26) { ingest(providers: $0) } // dépôt de fichiers et d'images
    }

    @ViewBuilder
    private var composerAccessoryRow: some View {
        MobileDictationNoteLine(note: MobileDictationNote.now(voiceKey, store), onSettings: { showSettings = true }, onRecord: { dictate() })
        if !isPad && ownsTake {
            MobileDictationRow(dictation: dictation, sendLabel: openThreadId == nil ? "Submit message" : "Send message",
                               onSend: { submit() }) // waits for the end of the take (issue #16)
                .padding(.horizontal, 4)
                .padding(.bottom, 4)
                .transition(.opacity)
        } else if uploads.showsWait, !ownsTake, !W4RawAudio.shared.recording { // the row below stops a recording
            MobileUploadWaitRow(queue: uploads, isPad: isPad) // #25
                .padding(.horizontal, isPad ? 8 : 4)
                .padding(.bottom, isPad ? 8 : 4)
                .transition(.opacity)
        } else {
            HStack(spacing: isPad ? 8 : 0) {
                // plateau "Add to message" (MobileAttachmentTray.swift)
                // Four resting controls only (UI reference audit 2026-12-19, item 1): +, model, mic, send.
                // Permissions, the thread's devices and tabs, and compaction live in the + menu.
                MobileComposerAttachControl(actions: trayActions, open: $showAttachTray, isPad: isPad,
                                            extras: AnyView(composerPlusExtras))
                    .e2eMarker("fd.composer.mode", value: MobileE2E.modeValue(permission)) // E2E contract
                // iPhone : modèle à portée du pouce, juste après le +.
                if !isPad && botChrome == nil { compactModelChip.padding(.leading, 4) } // [bots] the bot's engine is set in its Settings
                // iPhone: a risky mode (Full access) stays visible as one small glyph, not a row.
                if !isPad { MobilePermissionNote(permission: $permission, compact: true) }
                Spacer(minLength: 4)
                if isPad { modelChip }
                MobileComposerVoiceControl(
                    store: store, dictation: dictation, isPad: isPad, draft: voiceKey,
                    rawAudioMic: W4RawAudio.handlesMic(model: shownModelRaw) || W4RawAudio.shared.recording,
                    rawAudioCount: pendingAttachments.count + uploads.items.count,
                    rawAudioHint: $rawAudioHint, showVoiceSettings: $showVoiceSettings,
                    onRawAudioFile: { f in let queue = uploads; Task { await queue.attach(MobileAttachmentIntake.sources(files: [f]), store: store) } },
                    onMicTap: {
                        composerExpanded = true
                        if W4RawAudio.needsHint(model: shownModelRaw) && dictation.session.phase == .idle {
                            // [w4] Un modèle qui accepte l'audio propose le réglage une fois.
                            UserDefaults.standard.set("off", forKey: W4RawAudio.key)
                            rawAudioHint = true
                        } else {
                            dictate()
                        }
                    },
                    onStartDictation: { dictate() })
                MobileComposerSendControl(
                    store: store, canSend: canSend, followUp: MobileFollowUp(rawValue: store.followUpSetting) ?? .auto,
                    blockedReason: sendBlockedReason, // [threads-B1]
                    draftEmpty: promptText.isEmpty && pendingAttachments.isEmpty && uploads.items.isEmpty && !ownsTake,
                    onSend: { submit($0) }, sendButton: AnyView(sendButton(size: 36)))
            }
            .padding(.horizontal, isPad ? 8 : 4)
            .padding(.bottom, isPad ? 8 : 4)
        }
    }

    /// What the + menu holds after the attachments: the project of a new chat, permissions, the
    /// thread's surfaces, compaction.
    @ViewBuilder private var composerPlusExtras: some View {
        // iPad only: on iPhone the project is the icon in the new chat's header (MobileNewChatProjectButton).
        if isPad, openThreadId == nil, !store.userProjects.isEmpty {
            Picker(selection: Binding(get: { currentProject?.isNoProject == true ? "" : currentProject?.id ?? "" },
                                      set: { b1PickProject($0.isEmpty ? nil : $0) })) {
                Text("No project").tag("")
                // The daemon's built-in "No project" is the entry above, not a second one.
                ForEach(store.userProjects.filter { !$0.isNoProject }) { p in Text(p.name).tag(p.id) }
            } label: { Label("Project", systemImage: "folder") }
            .pickerStyle(.menu)
        }
        // iPhone new chat: computer and branch, which left the row above the composer.
        if !isPad && openThreadId == nil && embeddedThreadId == nil { MobileDraftPlusMenuItems(store: store, project: currentProject, showBranches: $showDraftBranches) }
        Section { MobilePermissionMenuItems(permission: $permission) }
        if let tid = openThreadId {
            MobileThreadSurfacesMenuItems(store: store)
            MobileThreadB1CompactMenuItem(store: store, threadId: tid) // [threads-B1]
        }
    }

    /// Puce modèle compacte du composer iPhone (une ligne) ; ouvre "Thread settings" (modèle, effort, Fast).
    private var compactModelChip: some View {
        Button { showModelPicker = true } label: {
            let raw = shownModelRaw.isEmpty ? (fallbackModelId ?? "claude") : shownModelRaw
            let label = MobileModelPickerPrefs.resolvedChipLabel(chipLabelRaw)
            MobileComposerModelChip(option: modelOptions.first { $0.id == raw }, fallback: raw,
                                    effort: effort, fast: fastModeOn,
                                    showsDetail: label == "full", iconOnly: label == "icon")
                .mobileZoomSource(.threadSettings, cornerRadius: 16) // [motion]
        }
        .buttonStyle(.plain)
        .haptic(.select, trigger: showModelPicker) { _, open in open } // [motion]
        .accessibilityLabel(modelControlLabel)
        .e2eMarker("fd.composer.model", value: composerProviderInstanceId) // E2E contract
    }

    /// E2E contract: provider instance id the next send goes to (`fd.composer.model` value).
    private var composerProviderInstanceId: String {
        sendPlan(threadId: openThreadId, threadProvider: openThread?.providerInstanceId).provider
    }

    private func submit() { submit(nil) }
    @State private var askFollowUp = false // "Ask each time", for a message that did not leave from the button (#11)

    /// The reply quote and context chips are part of the sent text: cleared only once a send path
    /// takes it, never before an early return that keeps the draft (UI audit iOS #3).
    /// Saved or cancelled: the field shows the draft of the chat again (#16).
    private func closeQueuedEdit() {
        guard let e = queuedEdit else { return }
        ComposerDraftStore.shared.dropEdit(e.runId)
        MSGlobalVoice.shared.letGo(voiceKey) // a take in progress goes on in the draft (#18)
        queuedEdit = nil
        promptText = ComposerDraftStore.shared.draft(voiceKey)?.text ?? ""
        takeRefused(voiceKey) // refused during the edit
    }

    private func clearQuoteAndChips() {
        replyQuote = nil
        replyComment = ""
        contextRefs = []
    }

    /// The composer after a send. Its files are with the message.
    private func emptyComposer() {
        clearQuoteAndChips()
        promptText = ""
        composerExpanded = false
        composerFocused = false
    }

    private var quoteAndComment: [String] { [replyQuote ?? "", replyComment] }

    /// What takes a message that waits for its files back into the field (#25).
    private var uploadWaitEdits: MobileUploadWaitEdits {
        MobileUploadWaitEdits(queue: uploads, words: promptText, quote: quoteAndComment, context: contextRefs.map(\.contextId),
                              composer: composerId, dropQuote: { replyQuote = nil; replyComment = "" })
    }

    /// `text` with what goes in front of it: the quoted answer and the context links.
    private func withQuoteAndLinks(_ message: String) -> String {
        var text = message
        if let q = replyQuote, !text.isEmpty {
            // [ios-screens] Lien « Assistant quote » (ScreensAssistantCitation.swift).
            let src = quoteSourceItem(q)
            let srcText = src?.kind.text ?? ""
            let start = replyQuoteStart ?? srcText.range(of: q).map { srcText.distance(from: srcText.startIndex, to: $0.lowerBound) } ?? 0
            let ctx = replyQuoteStart.map { MobileThreadB2Quote.context(of: q, in: srcText, start: $0) }
                ?? MobileScreensQuoteSheet.context(of: q, in: srcText)
            let c = AssistantCitation(environmentId: store.shell?.environment.environmentId ?? "local", threadId: openThreadId ?? "",
                                      messageId: src?.id ?? "", text: q, start: start, prefix: ctx.before, suffix: ctx.after, comment: replyComment)
            text = c.serialized + "\n\n" + text
        }
        if !contextRefs.isEmpty { // [ios-screens] liens de contexte (ScreensComposerContext.swift)
            let links = contextRefs.map(MobileScreensContextPaste.serialize).joined(separator: "\n")
            text = text.isEmpty ? links : links + "\n\n" + text
        }
        return text
    }

    /// The message with the choices of this composer.
    private func outgoing(_ text: String, _ files: [AssetRef], _ followUp: MobileFollowUp?) -> OutboxMessage {
        // Le provider du thread gagne, sauf modèle choisi par l'utilisateur pour ce thread (même règle que le Mac).
        // Brouillon : provider du modèle choisi s'il est disponible, sinon celui du projet, jamais claude-default d'office.
        let send = sendPlan(threadId: openThreadId, threadProvider: openThread?.providerInstanceId,
                            projectId: openThreadId == nil ? draftProjectId ?? Project.noProjectId : nil)
        let opts = turnOptions()
        // SEC3: the picked mode as is ("Auto-accept edits" used to go out as `auto`).
        var m = OutboxMessage(threadId: openThreadId ?? MessageOutbox.newThreadId(), text: text, attachments: files,
                              provider: send.provider, model: send.model, runtimeMode: RuntimeModes.validated(permission))
        (m.effort, m.thinking, m.fastMode, m.agent, m.selects) = (opts.effort, opts.thinking, opts.fastMode, opts.agent, opts.selects)
        // Tour en cours, fichiers compris : le daemon choisit Queue ou Steer (#11) ; un choix du menu est envoyé tel quel.
        if openThreadId != nil { m.followUp = followUp.map { $0 == .steer || $0 == .queue ? $0.rawValue : "auto" } ?? "auto" }
        return m
    }

    /// The message of this chat if the person leaves before its dictated words are final (#16). nil: a new chat,
    /// a queued edit or an answer to an approval, whose words stay in the draft.
    private func messageWhileDictating(_ followUp: MobileFollowUp?) -> OutboxMessage? {
        guard let t = openThread, queuedEdit == nil, !(t.pendingApprovals > 0 && t.runState.isAwaitingInput) else { return nil }
        return outgoing(withQuoteAndLinks(MobileSendAfterDictation.words), [], followUp)
    }

    /// `followUp` : choix du menu "Choose how to send this message" ; nil = réglage Follow-up.
    private func submit(_ followUp: MobileFollowUp?) {
        let queue = uploads
        guard queue.held == nil else { return } // sent already, it leaves with its files (#25)
        // Sent while dictating or while the take is still being transcribed: the field only shows the live
        // text. Stop, wait for the take to end (the slowest engine gives up after 20 s) and for its text to
        // reach the field, then send that. Sending at once, or after a fixed 3 s, sent a field the final
        // text then rewrote, or an empty one: the message was lost (issue #16).
        if MSGlobalVoice.shared.ownerKey == voiceKey, dictation.session.phase != .idle {
            let key = voiceKey, chat = openThreadId, late = messageWhileDictating(followUp), quote = quoteAndComment
            let sent = Set(queue.items.filter { $0.failed == nil }.map(\.id)) // on their way: they go with it (#25)
            Task {
                await MobileSendAfterDictation.endOfTake()
                guard openThreadId == chat, MSGlobalVoice.shared.shows(key, composerId) else {
                    return MobileSendAfterDictation.finish(key, message: late, quote: quote, sent: sent, store: store)
                }
                takeWords()
                if MobileSendAfterDictation.lost(sent, queue) { MobileSendAfterDictation.stays() } else { submit(followUp) }
            }
            return
        }
        if queue.busy, composerFocused { // the keyboard writes its last correction as it leaves, before the message waits (#25)
            let chat = openThreadId
            composerFocused = false
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                if openThreadId == chat { submit(followUp) }
            }
            return
        }
        MobileFrameProbe.shared.sendTapped() // Debug probe, "home>first message" (issue #26)
        // [threads-B1] Contrôles du brouillon avant tout envoi.
        if openThreadId == nil,
           let f = MobileThreadB1Draft.sendBlock(attachments: pendingAttachments.count, context: contextRefs,
                                                 environmentId: store.shell?.environment.environmentId,
                                                 environmentLabel: { id in store.peers.first { $0.environmentId == id }?.name }) {
            b1DraftFailure = f
            return
        }
        let text = withQuoteAndLinks(promptText.trimmingCharacters(in: .whitespacesAndNewlines))
        let files = pendingAttachments
        guard !text.isEmpty || !files.isEmpty || queue.busy || queuedEdit?.attachments.isEmpty == false else { return }
        // [w4] Use-thread-composer-state : un message en file reste dans son fil, `/side` ou `/btw` l'enverrait au principal.
        if let e = queuedEdit, e.threadId == openThreadId, let parsed = ComposerBuiltinCommand.parse(text),
           parsed.command == .side || parsed.command == .btw {
            MobileThreadPRLinks.alert("Queued message not updated",
                                      "A queued message can't move to a side chat. Remove \("/side") or \("/btw") to save it.")
            return
        }
        // [threads-B] `/side <question>`: the question starts a side chat (useStartSideChat).
        if let parent = openThread, let parsed = ComposerBuiltinCommand.parse(text), parsed.command == .side {
            if parsed.argument.isEmpty && files.isEmpty && !queue.busy {
                sideChatAlert = .init(title: "Ask a side question", message: "Type the question after /side, then send it.")
                return
            }
            let mode = RuntimeModes.validated(permission)
            let plan = sendPlan(threadId: parent.id, threadProvider: parent.providerInstanceId)
            queue.send(words: promptText, quote: quoteAndComment, needsFile: parsed.argument.isEmpty, empty: { emptyComposer() }) { files in
                let takes = DictationDraftTakes.shared.setAside(parent.id) // the audio stays until the host has the question (#18)
                Task {
                    let failure = await MobileThreadBSideChat.start(store: store, parent: parent, question: parsed.argument, attachments: files,
                                                                    runtimeMode: mode, provider: plan.provider, model: plan.model)
                    if let failure {
                        // Before what was typed since, in this chat even if another one is open (#16).
                        MessageOutbox.shared.reject(parent.id, RejectedMessage(text: text, reason: "", attachments: files))
                        sideChatAlert = failure
                    }
                    DictationDraftTakes.shared.settle(takes, delivered: failure == nil, backTo: parent.id)
                }
            }
            return
        }
        // [ios-threads] `/usage-limits` et `/feedback [raison]` ne partent pas comme un tour.
        if files.isEmpty, !queue.busy, let tid = openThreadId, let parsed = ComposerBuiltinCommand.parse(text),
           parsed.command == .usageLimits || parsed.command == .feedback {
            clearQuoteAndChips()
            promptText = ""
            composerFocused = false
            if parsed.command == .usageLimits {
                Task { await MobileThreadAComposerState.shared.openUsageLimits(store: store, threadId: tid) }
            } else if store.currentPage?.thread.id == tid,
                      store.currentPage?.items.contains(where: { $0.kind.type == "user_message" }) == false {
                // [w4] Sans session fournisseur (aucun message envoyé), le retour n'a rien à joindre.
                promptText = text // brouillon gardé
                MobileThreadPRLinks.alert("Start a \("Codex") chat first", "Send a message before you submit feedback.")
            } else {
                MobileThreadAComposerState.shared.sendFeedback(store: store, threadId: tid, command: text, reason: parsed.argument)
            }
            return
        }
        // ComposerQueuedEdit : l'envoi enregistre le message en attente modifié au lieu d'envoyer un tour.
        if let e = queuedEdit, e.threadId == openThreadId, !text.isEmpty || !e.attachments.isEmpty {
            queuedEditSaving = true // [threads-B1] Garde le brouillon et montre « Saving… » jusqu'à la réponse
            Task {
                if MobileThreadB1Test.on("FONDATION_TEST_QUEUED_EDIT_SLOW") { try? await Task.sleep(for: .seconds(4)) }
                let whole = ComposerDraftStore.shared.artifacts.message(text, for: ComposerDraftStore.editKey(e.runId)) // (#31)
                let saved = await store.editQueuedTurn(threadId: e.threadId, runId: e.runId, text: whole, keepAttachments: e.keptAttachments)
                queuedEditSaving = false
                // [ios-parity2] Échec, alerte et brouillon gardé.
                if !saved || MobileThreadB2Test.on("queued-edit-fail") {
                    if let q = await store.loadTurnQueue(threadId: e.threadId), !q.queued.contains(where: { $0.runId == e.runId }) {
                        // It left with its old text: the edit becomes the draft of the chat (#16).
                        ComposerDraftStore.shared.giveBackEdit(e.runId, original: e.originalText, to: e.threadId)
                        closeQueuedEdit()
                        MobileThreadPRLinks.alert("This message already started", "Your edit is in the composer.")
                        return
                    }
                    MobileThreadPRLinks.alert("Could not edit message", "Please try again.")
                    return
                }
                closeQueuedEdit()
                clearQuoteAndChips()
                composerExpanded = false
                composerFocused = false
            }
            return
        }
        // [ios-threads] A message sent while an approval waits is its feedback
        // (declines the request with this text). Feedback cannot carry attachments.
        if let tid = openThreadId, let t = openThread, t.pendingApprovals > 0, t.runState.isAwaitingInput {
            if !files.isEmpty || queue.busy { approvalFeedbackAlert = true; return }
            clearQuoteAndChips()
            promptText = ""
            composerExpanded = false
            composerFocused = false
            Haptics.play(.send)
            var m = OutboxMessage(threadId: tid, text: text)
            m.route = .decline // kept on this device until the host has it (#16)
            MobileMessageSend.send(m, store: store, from: voiceKey, inPlace: true)
            return
        }
        if MobileSendControl.asks(working: openThreadId != nil && openThread?.runState.isWorking == true, picked: followUp,
                                  setting: store.followUpSetting) {
            askFollowUp = true
            return
        }
        // The message is written on this device before the field empties and before any request (#16).
        let picked = draftProjectId
        if openThreadId == nil, MobileThreadB1Test.on("FONDATION_TEST_OUTBOX_SAVE_FAIL") { // [threads-B1] « Could not queue task »
            b1DraftFailure = .init(title: "Could not save chat", message: "The chat could not be saved to the outbox.")
            return
        }
        var m = outgoing(text, files, followUp)
        var prepare: (@MainActor () async -> Void)?
        if let tid = openThreadId {
            let fresh = freshSessionThreads.contains(tid), working = openThread?.runState.isWorking == true
            prepare = { [store] in
                if working { await store.migrateFollowUpSettingIfNeeded(oldKey: MobileFollowUp.oldSettingKey) }
                else if fresh { await store.startFreshSession(threadId: tid) }
                else { await MobileThreadB1ComposerState.shared.compactFirstIfNeeded(store, threadId: tid) } // [threads-B1]
            }
        } else {
            // « Just chat » (aucun projet) : le fil va dans le projet intégré « No project », jamais dans
            // le premier projet de la liste (avant, un chat sans projet partait dans un projet au hasard).
            let draft = MobileDraftContext.shared
            m.create = .init(projectId: picked ?? Project.noProjectId, title: W4ThreadTitle.title(text: text, attachments: files.count),
                             provider: m.provider ?? "claude-default", model: m.model, useWorktree: draft.worktree, baseBranch: draft.baseBranch)
            if let picked { MobileThreadB1ShareInbox.shared.consume(projectId: picked) } // [threads-B1]
        }
        m.environment = store.outboxEnvironment // the Mac of the tap
        let message = m, step = prepare, key = voiceKey, late = queue.busy
        queue.send(words: promptText, quote: quoteAndComment, needsFile: text.isEmpty, empty: { emptyComposer() }) { files in
            var m = message
            m.attachments = files.isEmpty ? nil : files
            m.create?.title = W4ThreadTitle.title(text: message.text, attachments: files.count)
            depart(m, from: key, late: late, prepare: step)
        }
        Haptics.play(.send)
    }

    /// The message leaves: at the tap, or `late`, once its files are with the daemon (#25). A late one opens its
    /// new chat only over the draft it comes from, never over what the person reads by then.
    private func depart(_ m: OutboxMessage, from key: String, late: Bool, prepare: (@MainActor () async -> Void)?) {
        let opens = embedded && embeddedThreadId == nil && (!late || MobileScreensUploadQueue.shown?.draft == key)
        MobileMessageSend.send(m, store: store, from: key, inPlace: !opens, select: !late || !embedded, prepare: prepare)
        freshSessionThreads.remove(m.threadId)
        if m.create != nil { MobileScreensUploadQueue.of(key).move(to: .of(m.threadId)) } // a file that failed keeps its Retry
    }

    /// The host refused a message for good: its words and files come back to this composer, with the reason. They wait in
    /// the outbox while the field does not show the draft of the chat: that draft would come back over them (#18).
    private func takeRefused(_ threadId: String) {
        guard queuedEdit == nil, MSGlobalVoice.shared.shows(threadId, composerId),
              let r = MessageOutbox.shared.takeRejected(threadId, into: voiceKey) else { return }
        promptText = [r.text, promptText].filter { !$0.isEmpty }.joined(separator: "\n\n")
        pendingAttachments = r.attachments + pendingAttachments.filter { !r.attachments.contains($0) }
        if !r.reason.isEmpty { sendRefusal = r.reason }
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

    // MARK: - Bannières système

    @State private var dismissedError: String?
    @State private var b1DraftFailure: MobileThreadB1Failure? // [threads-B1] alertes du brouillon
    @State private var b1ExtraDraftAttachments: [String] = []
    @Environment(\.dismiss) private var b1Dismiss
    @State private var sendRefusal: String? // [threads-A] send_turn refused by the daemon (managed policy)
    @State private var sideChatAlert: MobileThreadBSideChat.Failure? // [threads-B] `/side` alerts

    @ViewBuilder
    private var systemBanners: some View {
        // The app's one connection status (MobileConnectionPresence.swift): capsule, then card.
        MobileConnectionPresenceView(store: store, context: .thread)
            .mobileHostActionsHook(store: store) // Relaunch Mac app / Restart service (MobileHostRelaunch.swift)
        errorBanner
    }

    @ViewBuilder
    private var errorBanner: some View {
        if store.isConnected, MobileConnectionPhase.of(store) == .connected, let err = store.lastError, err != dismissedError {
            MobileErrorBanner(message: err, onRetry: { dismissedError = err; Task { await store.retryAfterError() } }) { dismissedError = err }
        }
    }

    // MARK: - Thread

    /// Bloc du fil, égalable : son body n'est réévalué que si l'élément, sa sortie ou le pli changent.
    @ViewBuilder
    private func timelineBlock(_ block: TimelineBlock, threadId: String) -> some View {
        switch block {
        case .item(let item):
            if item.kind.type == "handoff" {
                // [threads-B] HandoffRow "Context handoff" / modelSwitch note (FondationKit TimelineHandoffRow).
                TimelineHandoffItemRow(item: item)
                    .id(item.id)
            } else if botChrome != nil, TimelineBlock.proactiveIds.contains(item.id) {
                // [bots] A reply the bot wrote on its own (BotProactiveTimeline).
                VStack(alignment: .leading, spacing: 6) {
                    MobileProactiveBadge()
                    MobileTimelineRow(item: item, output: item.kind.commandId.flatMap { store.commandOutputs[$0] }) {
                        row(item, threadId: threadId).modifier(W4CopyThought(item: item))
                    }
                    .equatable()
                }
                .id(item.id)
            } else {
            if botChrome != nil, TimelineBlock.proactiveIds.contains(item.id) {
                // [bots] A reply the bot wrote on its own (BotProactiveTimeline).
                VStack(alignment: .leading, spacing: 6) {
                    MobileProactiveBadge()
                    MobileTimelineRow(item: item, output: item.kind.commandId.flatMap { store.commandOutputs[$0] }) {
                        row(item, threadId: threadId).modifier(W4CopyThought(item: item))
                    }
                    .equatable()
                }
                .id(item.id)
            } else {
            MobileTimelineRow(item: item, output: item.kind.commandId.flatMap { store.commandOutputs[$0] }) {
                row(item, threadId: threadId).modifier(W4CopyThought(item: item)) // [w4] « Copy thought »
            }
            .equatable()
            .id(item.id)
            }
            }
        case .work(_, let items, let dur, let running):
            MobileWorkFoldRow(items: items, durationMs: dur, running: running,
                              outputs: items.compactMap { $0.kind.commandId.flatMap { store.commandOutputs[$0] } }) {
                WorkedForRow(items: items, durationMs: dur, running: running, render: { it in
                    AnyView(row(it, threadId: threadId).modifier(W4CopyThought(item: it)).id(it.id))
                }, trailing: agentsChip(runId: items.first?.runId, threadId: threadId))
            }
            .equatable()
            .id(block.id)
        case .agents(_, let items):
            // [threads-B] Thread-subagent-group (live status from the child threads).
            MobileThreadBSubagentGroup(store: store, items: items, embedded: embedded)
                .id(block.id)
        case .artifacts(let items):
            ArtifactCardGroup(items: items).equatable().id(block.id)
        }
    }

    /// [threads-B] Run fold chip when the run started subagents.
    private func agentsChip(runId: String?, threadId: String) -> AnyView? {
        guard let runId, store.currentPage?.items.contains(where: { $0.runId == runId && ($0.kind.type == "subagent" || $0.kind.type == "workflow_opening") }) == true else { return nil }
        return AnyView(MobileThreadBAgentsChip(store: store, threadId: threadId, embedded: embedded))
    }

    @State private var scrollToEndToken = 0

    /// Donnée affichée par un bloc (MobileTimelineCollection) : l'hôte de la ligne ne reçoit une nouvelle vue que si elle change.
    private func timelineToken(_ block: TimelineBlock, context: TimelineContext, latestAssistantId: String? = nil) -> MobileTimelineToken {
        switch block {
        case .item(let item) where item.kind.type == "user_message":
            return .message(item, context: context, workingRunId: TimelineDebug.workingRunId(store.currentPage))
        case .item(let item):
            // [chat-ui] `latest` : la dernière réponse change de barre d'actions quand une nouvelle arrive.
            return MobileTimelineToken(items: [item], outputs: [item.kind.commandId.flatMap { store.commandOutputs[$0] }],
                                       // A plan stops turning and an answer shows its bar when their turn ends, without any change to the item.
                                       running: ["todo_list", "assistant_message"].contains(item.kind.type) && item.runId == TimelineDebug.workingRunId(store.currentPage),
                                       latest: item.id == latestAssistantId)
        case .work(_, let items, let dur, let running):
            return MobileTimelineToken(items: items, outputs: items.map { $0.kind.commandId.flatMap { store.commandOutputs[$0] } },
                                       running: running, durationMs: dur)        case .agents(_, let items):
            // Statut vivant lu dans les fils enfants : le jeton change avec eux.
            let live = MobileThreadBAgents.agents(of: items.first?.threadId ?? "", store: store).filter { a in items.contains { $0.id == a.id } }
            return MobileTimelineToken(items: items, outputs: live.map { "\($0.status)|\($0.title)" }, running: live.contains(where: \.live))
        case .artifacts(let items):
            return MobileTimelineToken(items: items, outputs: [], running: false)
        }
    }

    /// Lignes du fil pour la variante UICollectionView : mêmes vues que le LazyVStack, une par id stable.
    private func timelineRows(threadId: String, colWidth: CGFloat) -> MobileTimelineRows {
        guard let page = store.currentPage, page.thread.id == threadId else {
            // [threads-B] OpeningThreadLoadingScreen, offline-first: nothing cached yet. The skeleton is an
            // overlay over the whole timeline (MobileThreadSkeletonOverlay, see threadView), not a row, so it
            // fills the screen and leaves the collection's layout alone; the connection state is the status
            // pill above the composer, never a blocking screen. One empty row keeps the collection valid.
            return MobileTimelineRows(rows: [MobileTimelineRowSpec(id: "loading", content: AnyView(
                Color.clear.frame(height: 1).accessibilityHidden(true)))])
        }
        let machines = mobileTimelineMachines(store)
        let workingRun = page.thread.runState.isWorking ? page.thread.runState.runId : nil
        let blocks = TimelineBlock.cached(page.items, workingRunId: workingRun)
        let lastRow = MobileThreadB2ThinkingRow.last(blocks)
        let latestAssistant = embedded ? MobileTimelineLatest.assistantId(page, last: lastRow) : nil // [chat-ui]
        let working = TimelineDebug.workingRunId(store.currentPage)
        let retry = store.retryWorkspaceAction
        let context = TimelineContext(page: page)
        let loader: @MainActor (AssetRef) async -> URL? = { await store.downloadAssetForPreview($0) }
        func wrap<V: View>(_ v: V) -> AnyView {
            AnyView(v.frame(width: colWidth, alignment: .leading).frame(maxWidth: .infinity)
                .environment(\.timelineMachines, machines)
                .environment(\.timelineWorkingRunId, working)
                .environment(\.timelineContext, context)
                .environment(\.timelineRetryWorkspace, retry)
                .environment(\.timelineAssetLoader, loader)
                .environment(\.timelineStore, store)
                .environment(\.timelineLatestAssistantId, latestAssistant)) // [chat-ui]
        }
        var rows: [MobileTimelineRowSpec] = []
        rows.append(.init(id: "header", content: wrap(MobileTimelineHeader(store: store, page: page) { showTerminal = true })))
        let gaps = store.timelineGapItemIds
        if page.hasEarlier {
            // ThreadFeedLoadEarlierControl ; la collection garde la ligne du haut à sa place après l'ajout.
            let loading = $loadingEarlier
            rows.append(.init(id: "load-earlier", content: wrap(
                MobileFeedHistoryButton(title: "Load earlier activity", loadingTitle: "Loading earlier activity…",
                                        icon: "chevron.up", loading: loadingEarlier) {
                    MobileEarlierHistory.shared.load(store: store, page: page, anchor: nil, loading: loading)
                })))
        }
        // [chat-ui] Fil sans message : état vide clair (plus d'écran noir).
        if blocks.isEmpty && !page.hasEarlier {
            rows.append(.init(id: "empty-thread", content: wrap(MobileEmptyThreadState(page: page))))
        }
        var lastDay: Int? = nil
        for (i, block) in blocks.enumerated() {
            // [chat-ui] Séparateur de jour discret, seulement quand le jour change (et en tête si ce n'est pas aujourd'hui).
            if let ms = MobileTimelineDay.firstCreatedAtMs(block), ms > 0 {
                let day = MobileTimelineDay.key(ms)
                if day != lastDay && (lastDay != nil || !Calendar.current.isDateInToday(Date(timeIntervalSince1970: TimeInterval(ms) / 1000))) {
                    rows.append(.init(id: "day-\(day)", content: wrap(MobileTimelineDayDivider(createdAtMs: ms))))
                }
                lastDay = day
            }
            if let first = block.firstItemId, gaps.contains(first) {
                rows.append(.init(id: "gap-" + block.id, content: wrap(MobileTimelineGapRow(store: store, block: block, items: page.items, threadId: threadId))))
            }
            // Ligne de bloc : un index, sans fermeture par ligne (un fil de 3 000 tours en a 9 000).
            rows.append(.block(block.id, index: i, lead: { if case .work = block { WorkedForRow.touchLead } else { 0 } }()))
            // [threads-B] ThreadMovedDivider after the messages a moved thread brought with it.
            if let arrival = MobileThreadBMoveModel.shared.states[threadId]?.arrival, arrival.afterOrdinal > 0,
               block.lastOrdinalB == arrival.afterOrdinal {
                rows.append(.init(id: "thread-moved", content: wrap(MobileThreadBMovedDivider(store: store, arrival: arrival))))
            }
        }
        rows.append(.init(id: "b2-thinking", lead: MobileThreadB2ThinkingRow.lead(last: lastRow, page),
                          content: wrap(MobileThreadB2ThinkingRow(page: page, last: lastRow, connected: store.isConnected)))) // [threads-B2] IOS-1312
        rows.append(.init(id: "compacting", content: wrap(TimelineCompactingFooter(page: page, shownItems: MobileThreadB2ThinkingRow.shown(page)))))
        rows.append(.init(id: "guest-share", content: wrap(MobileGuestShareBar(store: store, threadId: threadId)))) // [guest]
        if let settled = page.thread.settledAtMs {
            rows.append(.init(id: "settled", content: wrap(settledFooter(threadId: threadId, settledAtMs: settled))))
        }
        rows.append(.init(id: "background", content: wrap(MobileBackgroundWorkLine(store: store, threadId: threadId, embedded: embedded))))
        // [threads-B] ThreadFeed footer "Context handoff pending": the next send changes the provider.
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
                                  token: { timelineToken(blocks[$0], context: context, latestAssistantId: latestAssistant) },
                                  firstItem: { i in
                                      let first = Self.blockItems(blocks[i]).first
                                      return (first?.id, first?.ordinal)
                                  })
    }

    private static func blockItems(_ b: TimelineBlock) -> [TurnItem] {
        switch b {
        case .item(let i): return [i]
        case .work(_, let items, _, _): return items
        case .agents(_, let items), .artifacts(let items): return items
        }
    }

    /// Position de lecture remise après un crash, un kill ou une éviction (ThreadScrollRestore) : ligne posée en
    /// haut de l'écran par la collection, une fois.
    @State private var scrollRestore: (threadId: String, rowId: String, offset: CGFloat)?

    /// Attend la page du fil (copie hors ligne, puis page du démon), retrouve la ligne enregistrée, charge au
    /// besoin quelques pages plus anciennes ; sinon le fil reste à sa fin.
    private func runScrollRestore(threadId: String) async {
        let positions = ThreadScrollPositions.shared
        let base = store.baseURL.absoluteString
        guard let saved = positions.restoreTarget(threadId: threadId, baseURL: base) else { return }
        let start = Date()
        var loads = 0
        while !Task.isCancelled {
            let waited = Date().timeIntervalSince(start)
            if let page = store.currentPage, page.thread.id == threadId {
                let run = page.thread.runState.isWorking ? page.thread.runState.runId : nil
                let rows = TimelineBlock.cached(page.items, workingRunId: run).map { b in
                    (id: b.id, itemIds: Self.blockItems(b).map(\.id))
                }
                switch ThreadScrollRestore.plan(saved, rows: rows, firstOrdinal: page.items.first?.ordinal,
                                                hasEarlier: page.hasEarlier, pageIsCached: store.currentPageIsCached,
                                                waited: waited, earlierLoads: loads) {
                case .row(let id, let offset):
                    scrollRestore = (threadId, id, CGFloat(offset))
                    return // la collection appelle finishRestore une fois la ligne posée
                case .loadEarlier:
                    loads += 1
                    guard let before = page.gapBeforeOrdinal ?? page.items.first?.ordinal else { break }
                    await store.loadThread(threadId, includeDiff: false, beforeOrdinal: before)
                    continue
                case .bottom:
                    positions.finishRestore(threadId: threadId)
                    return
                case .wait:
                    break
                }
            } else if waited > 15 {
                break
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        positions.finishRestore(threadId: threadId)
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

    /// [w4] Réglages > Chat > « Open threads at your last message » : ligne du dernier message de l'utilisateur.
    private func openAnchorId(threadId: String) -> String? {
        guard let page = store.currentPage, page.thread.id == threadId else { return nil }
        // A large question can be taller than the viewport. Start at its prompt,
        // not its dismiss button. Explicit reading-position restoration still wins.
        if let question = ThreadStatusLine.openingQuestion(thread: page.thread, items: page.items) {
            return question.id
        }
        guard W4OpenThreads.atLastUserMessage else { return nil }
        let run = page.thread.runState.isWorking ? page.thread.runState.runId : nil
        return W4OpenThreads.anchorId(TimelineBlock.cached(page.items, workingRunId: run))
    }

    private func collectionTimeline(threadId: String, colWidth: CGFloat) -> some View {
        // [chat-ui] The feed runs edge to edge: under the clear Liquid Glass header (iOS 26 soft scroll edge) and
        // under the composer down to the home indicator. UIKit keeps the rows clear of both bars with the safe
        // area (adjustedContentInset); the ZStack keeps the overlay below (scroll-to-end) inside the safe area.
        ZStack { AnyView(MobileTimelineCollection(model: timelineRows(threadId: threadId, colWidth: colWidth),
                                 scrollToEndToken: scrollToEndToken,
                                 focusId: quoteJumpId ?? readAloudItemId(threadId: threadId),
                                 focusRequest: voice.jumpRequest + quoteJumpToken,
                                 onFocusAway: { away in if voice.awayFromCurrent != away { voice.awayFromCurrent = away } },
                                 openThreadId: threadId, openAnchorId: openAnchorId(threadId: threadId),
                                 restoreThreadId: threadId,
                                 restoreRowId: scrollRestore?.threadId == threadId ? scrollRestore?.rowId : nil,
                                 restoreOffset: scrollRestore?.offset ?? 0,
                                 onRestored: { ThreadScrollPositions.shared.finishRestore(threadId: threadId) },
                                 onPosition: { [store] p in
                                     ThreadScrollPositions.shared.note(ThreadScrollPosition(
                                         threadId: threadId, baseURL: store.baseURL.absoluteString, rowId: p.rowId,
                                         itemId: p.itemId, ordinal: p.ordinal, offset: Double(p.offset), atEnd: p.atEnd))
                                 }) { far in
            withAnimation(.easeOut(duration: 0.18)) { showScrollToEnd = far }
        }
        .ignoresSafeArea(.container, edges: .vertical)) }
        .task(id: threadId) { await runScrollRestore(threadId: threadId) }
        .onReceive(NotificationCenter.default.publisher(for: .fondationJumpToThreadEnd)) { if ($0.object as? String) == threadId { scrollToEndToken += 1 } } // [THR-1]
        .overlay(alignment: .bottom) {
            if showScrollToEnd {
                // [chat-ui] Au-dessus du composer flottant.
                MobileAboveFloatingComposer {
                    // "3 new messages" capsule once messages land below (MobileNewMessagesPill.swift).
                    MobileScrollToEndControl(store: store, threadId: threadId) { scrollToEndToken += 1 }
                        .frame(maxWidth: .infinity, alignment: .trailing) // calm chrome: at the edge, off the text
                        .padding(.trailing, 12).padding(.bottom, 8)
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.8)))
            }
        }
    }

    private func threadView(threadId: String, width: CGFloat) -> some View {
        let colWidth = max(0, min(width - 24, 736))
        // [chat-ui] Composer Liquid Glass flottant : le fil prend toute la hauteur et défile dessous
        // (MobileChatUI.swift). Fil SwiftUI de secours : pile verticale comme avant.
        return MobileFloatingComposerStack(floating: MobileTimelineMode.uikit, files: showsAttachmentStrip) {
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
                            MobileThreadB2ThinkingRow(page: page, last: MobileThreadB2ThinkingRow.last(blocks), connected: store.isConnected) // [threads-B2] IOS-1312
                            TimelineCompactingFooter(page: page, shownItems: MobileThreadB2ThinkingRow.shown(page))
                            MobileGuestShareBar(store: store, threadId: threadId) // [guest]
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
                    .environment(\.timelineContext, TimelineContext(page: store.currentPage))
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
                    } else if let page = store.currentPage, page.thread.id == threadId,
                              let question = ThreadStatusLine.openingQuestion(thread: page.thread, items: page.items) {
                        proxy.scrollTo(question.id, anchor: .top)
                    } else {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .onAppear {
                    if let anchor = openAnchorId(threadId: threadId) {
                        proxy.scrollTo(anchor, anchor: .top)
                    } else {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .fondationJumpToThreadEnd)) { note in
                    guard note.object as? String == threadId else { return }
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                // floating-working-control.tsx : "Scroll to end" dès que la fin du fil n'est plus visible.
                .onScrollGeometryChange(for: Bool.self) { g in
                    g.contentSize.height - (g.contentOffset.y + g.containerSize.height) > 240
                } action: { _, far in
                    withAnimation(.easeOut(duration: 0.18)) { showScrollToEnd = far }
                }
                .overlay(alignment: .bottom) {
                    if showScrollToEnd {
                        MobileScrollToEndButton { withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo("bottom", anchor: .bottom) } }
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .padding(.trailing, 12).padding(.bottom, 8)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.8)))
                    }
                }
            }
            } }
            // [threads-B] First open with nothing cached: full-height skeleton over the timeline, removed with a
            // crossfade when the page arrives (the animation is scoped to this overlay, not to the feed).
            .overlay {
                let opening = store.currentPage?.thread.id != threadId
                ZStack {
                    // D11: a first page that keeps failing shows an error with Retry, not an endless skeleton.
                    if opening, let failure = store.threadLoadFailed(threadId) {
                        ThreadLoadFailedView(message: failure.message) { Task { await store.retryThreadLoad() } }
                            .transition(.opacity)
                    } else if opening {
                        MobileThreadSkeletonOverlay(columnWidth: colWidth).transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.22), value: opening)
            }
            // [w4] Prompt-link-actions : brouillon vide, le prompt le remplit ; sinon « Replace draft? ».
            .onReceive(NotificationCenter.default.publisher(for: .w4PromptLinkApply)) { note in
                guard let text = note.userInfo?["text"] as? String else { return }
                let notice = note.userInfo?["notice"] as? String
                if promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    promptText = text
                    composerExpanded = true
                    MobileAttachmentMedia.shared.show(notice: notice)
                } else {
                    let alert = UIAlertController(title: "Linked prompt ready. Replace draft?", message: notice, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "Keep mine", style: .cancel))
                    alert.addAction(UIAlertAction(title: "Replace", style: .default) { _ in
                        promptText = text
                        composerExpanded = true
                    })
                    W4PromptLinks.present(alert)
                }
            }
            // "Use template" / "Add to chat" : texte ajouté au composer (règle O7 pour les modèles).
            .onReceive(NotificationCenter.default.publisher(for: .fondationAddToChat)) { note in
                guard let text = note.object as? String else { return }
                if text.hasPrefix(ArtifactTemplate.appendMarker) {
                    promptText = ArtifactTemplate.append(String(text.dropFirst(ArtifactTemplate.appendMarker.count)), to: promptText)
                } else {
                    promptText += (promptText.isEmpty || promptText.hasSuffix("\n") ? "" : "\n") + text
                }
                composerExpanded = true
            }
            // iOS onCiteText (ThreadFeed.tsx) : "Cite" du menu de sélection, citation au-dessus du composer.
            .onReceive(NotificationCenter.default.publisher(for: .fondationCiteText)) { note in
                guard let text = note.object as? String, !text.isEmpty else { return }
                // [ios-parity2] Citation sérialisée + brouillon sous la limite d'envoi.
                let probe = AssistantCitation(environmentId: store.shell?.environment.environmentId ?? "local", threadId: store.selectedThreadId ?? "",
                                              messageId: quoteSourceItem(text)?.id ?? "", text: text, start: 0, prefix: "", suffix: "", comment: "")
                if probe.serialized.count + 2 + promptText.count > MobileThreadB1ComposerState.maxInputChars {
                    MobileThreadPRLinks.alert("Could not add quote", "This quote would make the message too long to send. Shorten the draft or select less text.")
                    return
                }
                // [ios-parity2] collectMobileAssistantTextSelectors vide : passage introuvable dans le message source.
                if quoteSourceItem(text) == nil && !MobileQuoteLocator.found(text, in: store.currentPage?.items.compactMap { $0.kind.text } ?? []) {
                    MobileThreadPRLinks.alert("Unable to locate quote", "Select more surrounding text to cite its source accurately.")
                    return
                }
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
                    // [threads-B2] Pas de connexion HTTP = "Reconnect to the environment and try again."
                    guard store.isConnected, !MobileThreadB2Test.on("share-offline") else {
                        MobileShareSheet.fail("Reconnect to the environment and try again."); return
                    }
                    Task {
                        guard let data = await store.readFileData(projectId: pid, path: rel) else { MobileShareSheet.fail(); return }
                        MobileShareSheet.present(data: data, name: (rel as NSString).lastPathComponent)
                    }
                case .openInFileViewer:
                    // [wave19] ThreadFeed « View instructions » / « Open in file viewer » : écran du fichier.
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
        } bottom: { // [chat-ui] tout ce qui suit flotte au-dessus du bas du fil
            NoticeBannerHost(placement: .composer, insets: EdgeInsets(top: 0, leading: 0, bottom: 8, trailing: 0)).frame(width: colWidth) // [notices] other threads, one at a time + "+N"
            if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }), t.runState.isPausedLimit, hasNoMessageField(t) { UsageLimitCard(store: store, thread: t, attached: false).frame(width: colWidth).padding(.bottom, 8) }
            if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }), MobileThreadBChatGptLimit.applies(t) { MobileThreadBChatGptLimitCard(thread: t).frame(width: colWidth).padding(.bottom, 8) } // [threads-B]
            if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }) {
                MobileThreadStatusStack(store: store, thread: t, colWidth: colWidth, awayFromEnd: showScrollToEnd)
            }
            MobileThreadChildInputPill(store: store, threadId: threadId).padding(.bottom, 8) // [ios-threads] ThreadDetailScreen child-input
            MobileThreadAChildApprovals(store: store, threadId: threadId).frame(width: colWidth) // [threads-A] ChildThreadApprovals
            if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }) { MobileThreadGoalPill(store: store, thread: t).padding(.bottom, 8) } // [ios-thread] objectif (MobileThreadGoals.swift)

            if let t = store.shell?.activeThreads.first(where: { $0.id == threadId }), let n = t.queuedTurns, n > 0, queuedEdit == nil {
                MobileQueuedRow(store: store, threadId: threadId, count: Int(n)) { queueSheetThread = threadId }.id(threadId).frame(width: colWidth) // #11
            }
            if let e = queuedEdit, e.threadId == threadId {
                MobileQueuedEditBanner(saving: queuedEditSaving, attachments: e.attachments,
                                       loader: { await store.downloadAssetForPreview($0) },
                                       onRemoveAttachment: { f in queuedEdit?.attachments.removeAll { $0 == f } }) { closeQueuedEdit() }
                    .frame(width: colWidth)
            }
            MobileThreadOutboxRows(threadId: threadId, store: store) { m in // [threads-B1] Thread outbox (« Pending »)
                if MobileMessageSend.closeUncreated(m, store: store, edit: true) { return }
                if let back = MobileThreadOutbox.shared.take(m.id, into: voiceKey) {
                    promptText = [back.text, promptText].filter { !$0.isEmpty }.joined(separator: "\n\n")
                    pendingAttachments += (m.attachments ?? []).filter { !pendingAttachments.contains($0) }
                    composerExpanded = true
                }
            }
            .frame(width: colWidth)
            .onChange(of: MessageOutbox.shared.rejected[threadId], initial: true) { _, r in if r != nil { takeRefused(threadId) } }
            MobileThreadSideChatsRow(store: store, threadId: threadId).frame(width: colWidth) // [ios-threads] ThreadSideChatsRow
            ArtifactDraftChip(draftKey: queuedEdit.map { ComposerDraftStore.editKey($0.runId) } ?? voiceKey, store: store).frame(width: colWidth) // #31
            MobileThreadBHandoffCard(store: store, threadId: threadId).frame(width: colWidth) // [threads-B] ThreadHandoffCard
            // Offline-first status pill (MobileThreadConnectionStatus) in place of the reconnect banners.
            MobileThreadConnectionStatus(store: store).mobileHostActionsHook(store: store) // MobileHostRelaunch.swift
                .frame(width: colWidth).padding(.bottom, 8)
            if store.isConnected, MobileConnectionPhase.of(store) == .connected, let err = store.lastError, err != dismissedError {
                MobileErrorBanner(message: err, onRetry: { dismissedError = err; Task { await store.retryAfterError() } }) { dismissedError = err }.frame(width: colWidth).padding(.bottom, 8)
            }
            // ReadAloudBar au-dessus du composer replié aussi (le composer déplié l'affiche lui-même).
            if voice.currentText != nil, !(isPad || composerExpanded) {
                MobileReadAloudBar(voice: voice).frame(width: colWidth).padding(.bottom, 6)
            }
            // [ios-screens] [threads-B1] Floating browser preview and "Model unavailable" over the composer; devices
            // and browser tabs sit in the composer's accessory row (inline), never over the messages.
            MobileScreensThreadPreviewControls(
                store: store, threadId: threadId,
                modelUnavailable: MobileThreadB1ComposerState.modelUnavailable(store, thread: store.shell?.activeThreads.first { $0.id == threadId })
            ) { showModelPicker = true }
            Group {
                if let sub = store.shell?.activeThreads.first(where: { $0.id == threadId }), MobileSubagents.isSubagent(sub) {
                    MobileSubagentBar(store: store, thread: sub, embedded: embedded)
                } else if MobileThreadBMoveModel.shared.departed(threadId) != nil {
                    EmptyView() // [threads-B] a moved thread's copy is read-only (ThreadHandoffCard)
                } else if BotRoomState.shared.room?.isRoom(threadId: threadId) == true {
                    MobileBotsRoomBar() // [bots] the team room is read-only (409 room_read_only)
                } else if store.isThreadArchived(threadId) {
                    // Archived (here or on another device): read-only, the daemon refuses a turn.
                    ArchivedThreadComposerBar(fontSize: 15) { await store.unarchiveFromThread(threadId) }
                        .padding(.bottom, 8)
                } else if let page = store.currentPage, page.thread.id == threadId,
                          ThreadStatusLine.answerCard(thread: page.thread, items: page.items) != nil {
                    // Keep the message draft in the shell. Only the request card edits
                    // and submits an answer (including attachments and multi-part forms).
                    // The recording bar goes with the composer: the take ends, its words in the draft (#16).
                    Color.clear.frame(height: 0).onAppear { if ownsTake { MSGlobalVoice.shared.stop() } }
                } else {
                    // Composer iPhone à deux niveaux (style app Claude) : champ arrondi en haut, rangée d'accessoires
                    // dessous ; replié ou non, le champ est directement saisissable.
                    fullComposer(newThread: false)
                        .holdsPullDown() // #28: only the page closes the chat
                        .modifier(MobileThreadB1ViewOnly(store: store)) // [threads-B1]
                        .firstMessageComposer()
                        .background { if embedded && !isPad { MobileComposerZoomAnchor(role: .chat).accessibilityHidden(true) } } // [motion]
                }
            }
            .frame(width: colWidth)
            .task(id: "\(threadId)|\(store.currentPage?.items.count ?? 0)|\(store.selectedThread?.runState.isWorking == true)") {
                await MobileThreadB1ComposerState.shared.loadSuggestion(store, threadId: threadId) // [threads-B1]
            }
            // [bots] The team room, read again on each daemon change and each thread opened.
            .task(id: "\(store.baseURL.absoluteString)|\(threadId)") { await BotRoomState.shared.refresh(store) }
            Color.clear.frame(height: isPad ? 12 : 8) // iPhone: the home composer's own gap, one place on both screens
                .task(id: store.baseURL) { await MobileThreadB2Scopes.shared.load(store.baseURL) } // [threads-B1] view only or not
        }
    }

    // MARK: - [threads-B1] suggestion et collage

    /// Une approbation en attente fait du message un refus.
    private var composerPlaceholder: String {
        // The home keeps its own words while a chat over it holds the store: the composer the chat
        // grows out of and shrinks into never turns into "Reply" (MobileComposerZoom).
        if homeDraft { return "Ask anything" }
        if let t = store.selectedThread, t.pendingApprovals > 0, t.runState.isAwaitingInput {
            // Claude reçoit le texte comme motif du refus ; les autres agents refusent puis lisent le message.
            // [THR-1] Typed text still declines and redirects; the words say what to do first.
            return ThreadStatusLine.composerPlaceholder(t) ?? "Answer above, or type to redirect"
        }
        if let p = ThreadStatusLine.composerPlaceholder(store.selectedThread) { return p } // [THR-1] question
        if let botChrome { return "Message \(botChrome.name)" }
        // Two words, no syntax tutorial (minimal pass, 2026-12-19): @ files, $ skills and / commands
        // still work as typed triggers.
        return store.selectedThreadId == nil ? "Ask anything" : "Reply"
    }

    /// Suggestion du composer vide : texte fantôme, une espace la prend.
    private var b1Suggestion: String? {
        guard !homeDraft, let tid = store.selectedThreadId, promptText.isEmpty || promptText == " " else { return nil }
        return MobileThreadB1ComposerState.shared.suggestion[tid]
    }

    private func dismissDraft() { if embedded { b1Dismiss() } }

    /// [threads-B1] Le brouillon gardé suit le projet choisi.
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
        let there = MobileScreensUploadQueue.of(MobileVoiceKey.draft(pid ?? embeddedProjectId))
        // The files come along (#25). A message that waited there comes back, words first.
        if let words = uploads.move(to: there) { promptText = [words, promptText].filter { !$0.isEmpty }.joined(separator: "\n\n") }
        let text = MobileVoiceKey.moveDraft(from: old, to: pid ?? embeddedProjectId, text: promptText, files: pendingAttachments, by: composerId)
        draftProjectId = pid
        showDraft(there.draft, text) // the words of a take come along (#18)
        there.show(in: composerId) { emptyComposer() }
        MobileLaunchRoute.recordProject(pid) // dernier projet utilisé (écran d'ouverture New chat)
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
            uploads.start(store: store, filename: name, mime: "text/plain", data: Data(text.utf8))
        }
    }

    private func settledFooter(threadId: String, settledAtMs: Int64) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle").glyphFont(12)
            Text("Settled \(FStyle.relative(settledAtMs)) ago")
            Text("·").accessibilityHidden(true)
            Button("Un-settle") { Task { await store.settleThread(threadId, settled: false) } }
                .buttonStyle(.plain)
                .foregroundStyle(FStyle.fg(scheme))
        }
        .textFont(12.5)
        .foregroundStyle(FStyle.fgMuted(scheme))
    }

    private func row(_ item: TurnItem, threadId: String) -> TurnItemRow {
        TurnItemRow(
            item: item,
            liveCommandOutput: item.kind.commandId.flatMap { store.commandOutputs[$0] },
            callbacks: TurnItemCallbacks(
                onApprove: { reqId, mode, fb in
                    Haptics.play(.approval(mode: mode))
                    Task { await store.respondApproval(requestId: reqId, mode: mode, feedback: fb) }
                },
                onAnswerQuestion: { reqId, ans in Task { await store.respondUserInput(threadId: threadId, requestId: reqId, answer: ans) } },
                onApprovePlan: { itemId, ok, fb in Task { await store.approvePlan(itemId: itemId, approved: ok, feedback: fb) } },
                onRollbackCheckpoint: { cpId in Task { await store.rollbackCheckpoint(threadId: threadId, checkpointId: cpId) } },
                // Pile de navigation au lieu d'un changement de sélection sur place, et pas pendant le défilement.
                onOpenChildThread: { cid in MobileSubagents.open(cid, store: store, embedded: embedded) },
                onOpenDiffFile: { _ in openReview() },
                onFetchCommandOutput: { cid in Task { await store.fetchCommandOutput(commandId: cid) } },
                onSpeakText: { txt in voice.speak(txt) },
                onEditFromHere: { req in promptText = [ComposerDraftStore.shared.artifacts.take(req.text, for: queuedEdit.map { ComposerDraftStore.editKey($0.runId) } ?? voiceKey), promptText].filter { !$0.isEmpty }.joined(separator: "\n\n"); Task { _ = await store.editFromHere(req) } },
                onFork: { id in
                    guard !MobileScrollTapGuard.shared.blocksTap else { return }
                    if let it = store.currentPage?.items.first(where: { $0.id == id }) {
                        Task {
                            // MobileThreadFork : titre "<> fork" et alertes (Could not confirm fork / Fork created).
                            guard await MobileThreadFork.fork(store: store, item: it) != nil else { return }
                            // Le fork devient l'écran du haut de la pile.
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
                // [ios-threads] Cartes Feedback / Handoff : erreur affichée dans la carte.
                onRequestActionChecked: { act in await store.respondChecked(to: act, threadId: threadId) }
            )
        )
    }

    /// The embedded screen takes the store: its thread (or none, for a draft), its page, its drafts.
    private func claimStore() {
        let mine = MSGlobalVoice.shared.shows(voiceKey, composerId) // claimed twice in a row: its field is newer than the kept draft
        var text = MSGlobalVoice.shared.leave(voiceKey, promptText, by: composerId) ?? promptText
        if embedded {
            // Offline-first: the cached transcript is on screen from the first frame.
            if let id = embeddedThreadId { store.showCachedPage(threadId: id) }
            store.selectedThreadId = embeddedThreadId
            if embeddedThreadId == nil {
                let pid = draftProjectId ?? embeddedProjectId // the project picked here stays, the files are kept under it (#25)
                store.currentPage = nil; draftProjectId = pid
            }
            // The unsent words of the chat, of the new chat of the project or of the message being edited come back
            // before those of a take (#16, #18).
            let kept = editKey.map { ComposerDraftStore.shared.draft($0)?.text ?? text } ?? MobileKeptDraft.text(voiceKey)
            if !mine { text = MobileKeptDraft.restored(field: text, kept: kept, again: draftShown) }
            draftShown = true
            if queuedEdit == nil, pendingAttachments.isEmpty, let d = ComposerDraftStore.shared.draft(voiceKey) { pendingAttachments = d.attachments }
        }
        showDraft(voiceKey, text)
        guard embedded else { return }
        uploads.show(in: composerId) { emptyComposer() }
        takeComposerInbox()
        if embeddedThreadId == nil {
            // [threads-A] DraftThreadHeader reads the project folder's git status.
            if let pid = draftProjectId ?? embeddedProjectId { Task { await store.refreshGit(projectId: pid) } }
        }
    }

    /// The field holds the draft `key` again, `text`, with the words of a take that waited for it (#18).
    private func showDraft(_ key: String, _ text: String) {
        let full = MSGlobalVoice.shared.show(key, in: composerId, text, kept: editKey) { emptyComposer() }
        if promptText != full { promptText = full }
        takeRefused(key) // a message refused meanwhile
    }

    /// Another screen covers this one, or it goes away: what is said from now on waits for its return.
    private func leaveDraft(covered: Bool) {
        if let text = MSGlobalVoice.shared.leave(voiceKey, promptText, by: composerId, covered: covered), text != promptText { promptText = text }
    }

    /// This composer shows another draft without `b1PickProject`: the web shell has one composer for every chat.
    private func moveDraft(from old: String, to key: String) {
        if let text = MSGlobalVoice.shared.leave(old, promptText, by: composerId) { showDraft(key, text) }
    }

    /// The person writes or speaks here: the draft, and the words of a take, come to this composer (the same chat can be
    /// open in two windows of the iPad).
    private func claimAgain() { if !covered, !MSGlobalVoice.shared.shows(voiceKey, composerId) { claimStore() } }

    private func dictate() {
        claimAgain()
        MSGlobalVoice.shared.toggle(key: voiceKey, label: voiceLabel)
    }

    /// The final words of a take are in the field now, not at the next update.
    private func takeWords() {
        if let text = MSGlobalVoice.shared.fill(voiceKey, promptText, by: composerId, kept: editKey), text != promptText { promptText = text }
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
        // The home draft under the opened chat reads the same variables: the panel is the chat's.
        if embedded, let t = env["FONDATION_THREAD"], embeddedThreadId != t { return }
        if let s = env["FONDATION_SURFACE"], let surf = MobileSurface.allCases.first(where: { $0.key == s }) { rightSurface = surf }
        switch env["FONDATION_PANEL"] {
        case "right": // a cover asked for while the chat is still being pushed is dropped
            Task { try? await Task.sleep(for: .seconds(1)); showRightPanel = true }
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
        a.durationMs == b.durationMs && a.running == b.running
            && a.items == b.items && a.outputs == b.outputs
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
    /// Persisted key (`FONDATION_SURFACE`), the registry descriptor's id.
    var key: String { descriptor.id }

    var icon: FIconName { FIconName(rawValue: descriptor.fIcon) ?? .files }

    /// Libellés des surfaces du panneau ("Add panel surface").
    var surfaceLabel: String { descriptor.title }
}

// MARK: - Petits composants

struct MobileIconButton: View {
    @Environment(\.colorScheme) private var scheme
    let icon: FIconName
    let label: String
    var active = false
    var size: CGFloat = 32
    var restColor: Color?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            FIcon(name: icon, size: 16, color: active ? FStyle.fg(scheme) : (restColor ?? FStyle.fgMuted(scheme)))
                .frame(width: size, height: size)
                .background(active ? FStyle.pill(scheme) : .clear)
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
    /// Icône du projet (FondationKit) : celle que le démon a trouvée, sinon l'icône générée.
    var body: some View {
        ProjectIconView(name: name, size: size)
    }
}

/// Carré pointillé pour "No project".
struct NoProjectGlyph: View {
    @Environment(\.colorScheme) private var scheme
    var size: CGFloat = 14
    var body: some View {
        RoundedRectangle(cornerRadius: 2.5)
            .stroke(FStyle.fgMuted(scheme), style: StrokeStyle(lineWidth: 1.2, dash: [2, 2]))
            .frame(width: size - 2, height: size - 2)
            .frame(width: size, height: size)
    }
}


/// Feuille de partage système d'un fichier de l'espace de travail.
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


extension View {
    /// Composer en Liquid Glass (iOS 26), comme la barre de saisie ; fond plein et bordure avant iOS 26.
    @ViewBuilder
    func mobileComposerGlass<S: Shape>(_ shape: S, fallback: Color, border: Color) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(fallback, in: shape).overlay(shape.stroke(border, lineWidth: 1))
        }
    }
}

/// [ios-parity2] Le texte sélectionné est le rendu du Markdown : on compare sans la ponctuation Markdown ni les blancs.
enum MobileQuoteLocator {
    static func normalized(_ s: String) -> String {
        String(s.unicodeScalars.filter { !"*_`#>~[]".unicodeScalars.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
    }
    static func found(_ quote: String, in sources: [String]) -> Bool {
        let q = normalized(quote)
        return !q.isEmpty && sources.contains { normalized($0).contains(q) }
    }
}
