# Refonte iPad : coquille native (plan d'implémentation)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal :** remplacer le layout iPad fait main par une racine iPad native (`PadRoot`) : onglets `.sidebarAdaptable`, `NavigationSplitView` par onglet, `.inspector` dans le fil, modèle de navigation par scène. L'iPhone ne change pas.

**Architecture :** `FondationMobileApp` choisit `PadRoot` quand `userInterfaceIdiom == .pad`. Tout l'état de navigation d'une fenêtre vit dans `PadNavigationModel` (`@Observable`, `@State` de la scène), et toutes les entrées externes passent par `PadNavigationModel.route(_:)`, testable sans vue. Le fil réutilise `MobileShellView` dans un nouveau mode `padChrome` qui ne garde que la colonne principale ; barre d'outils, inspecteur et popovers sont fournis par `PadThreadScreen`.

**Tech Stack :** Swift 6, SwiftUI iOS 18 (`TabView` `.sidebarAdaptable`, `TabSection`, `NavigationSplitView`, `.inspector`, `.popover`, `openWindow`), XcodeGen, XCTest, simulateurs `iPad` et `iPhone`.

**Spec :** `docs/superpowers/specs/2026-12-17-ipad-redesign-design.md`

## Global Constraints

- Cible iOS `18.0` (`apple/Apps/FondationMobile/project.yml`). Aucune API plus récente sans `if #available`.
- Choix de racine sur l'appareil (`UIDevice.current.userInterfaceIdiom == .pad`), jamais sur la size class.
- Aucune vue du périmètre iPad ne lit `UIScreen.main` ni n'utilise `GeometryReader` pour son layout principal.
- Largeurs : colonne de lecture max `760` pt ; accueil composer max `720` pt ; inspecteur `.inspectorColumnWidth(min: 320, ideal: 400, max: 720)`.
- Raccourcis : `⌘N` nouveau chat, `⌘F` recherche, `⌘1` à `⌘6` onglets, `⌘⌥I` inspecteur, `⌘⌥1` à `⌘⌥7` surfaces, `⌘↩` envoyer, `Esc` interrompre.
- Drapeau `fondation.pad.newShell` : vrai par défaut, modifiable en `#if DEBUG` seulement, retiré à la tâche 11.
- Fichiers source sous 1 500 lignes (`scripts/check-file-size.sh`) ; un fichier déjà au-dessus ne grossit pas.
- Hooks de test (`FONDATION_*` lus dans `UserDefaults`) dans `#if DEBUG` (`scripts/check-debug-hooks.sh`).
- Couleurs : jetons `MStyle` / `FStyle` existants, pas de nouveau `FStyle.hex(0x...)`. Texte sur `MStyle.primary` : `MStyle.onPrimary`.
- Simulateurs : réutiliser `iPad` et `iPhone` par leur nom, jamais `simctl create` ; `simctl shutdown` en fin de test. Pilotage par les outils device (`device_open`), pas `simctl` pour les gestes.
- Commits : pas de ligne d'attribution, pas de tiret cadratin. La signature lit `~/.ssh/github_signing` : lancer `git commit` hors sandbox.
- Pas de git worktree.

## Commandes

```bash
# depuis apple/Apps/FondationMobile
xcodegen generate -q
# tests unitaires (simulateur iPad)
xcodebuild test -project FondationMobile.xcodeproj -scheme FondationMobile \
  -destination 'platform=iOS Simulator,name=iPad' -only-testing:FondationMobileTests -quiet
# build iPhone (non-régression)
xcodebuild build -project FondationMobile.xcodeproj -scheme FondationMobile \
  -destination 'platform=iOS Simulator,name=iPhone' -quiet
```

Appelées plus bas « tests unitaires » et « build iPhone ». Succès : `** TEST SUCCEEDED **` / `** BUILD SUCCEEDED **`.

## Review Focus

1. **Fil supprimé ou inconnu pendant qu'il est sélectionné** (autre appareil, `fondationThreadNotFound`) : le détail montre `MobileThreadBUnavailableScreen`, la sélection Chats est effacée, aucun crash. Test : tâche 2, `test_threadNotFound_clearsSelection`.
2. **Onglet sélectionné masqué par "Navigation tabs"** pendant qu'il est affiché : retour à Chats, pas d'écran vide. Test : tâche 2, `test_hidingCurrentTab_fallsBackToChats`.
3. **Brouillon devenu fil** (`mobileReplaceThread` `instant`) : la sélection passe au nouveau fil sans recharger l'écran ni perdre l'inspecteur. Test : tâche 2, `test_replaceDraftInstant_keepsInspectorState`.
4. **Texte "Start a thread" d'une PR quand le fil met du temps à s'ouvrir** : le texte attend le composer, il n'est jamais perdu ni inséré dans un autre fil. Test : tâche 2, `test_pendingInsert_onlyForTargetThread`.
5. **Deux fenêtres sur le même fil** : chaque fenêtre garde son propre état d'inspecteur. Test : tâche 2, `test_twoModels_independentInspector`.

---

## Lot 1 : coquille

### Task 1 : cible de tests unitaires

**Files :**
- Modify : `apple/Apps/FondationMobile/project.yml` (nouvelle cible + schéma)
- Create : `apple/Apps/FondationMobile/UnitTests/SmokeTests.swift`

**Interfaces :**
- Produces : cible `FondationMobileTests` (`bundle.unit-test`, hôte `FondationMobile`, `@testable import FondationMobile`), lancée par la commande « tests unitaires ».

- [ ] **Step 1 :** ajouter dans `project.yml` la cible `FondationMobileTests` : `type: bundle.unit-test`, `platform: iOS`, `sources: [UnitTests]`, `dependencies: [{target: FondationMobile}]`, réglages calqués sur `FondationMobileUITests` (`PRODUCT_BUNDLE_IDENTIFIER: com.ultra.fondation.mobile$(E2E_BUNDLE_SUFFIX).tests`, `TEST_HOST`/`BUNDLE_LOADER` par défaut XcodeGen, `CODE_SIGNING_ALLOWED: NO`). Ajouter `FondationMobileTests` dans `schemes.FondationMobile.test.targets` et `build.targets` (`[test]`).
- [ ] **Step 2 :** écrire `SmokeTests.test_appModuleLoads` : `XCTAssertEqual(MobileSurface.allCases.count, 7)`.
- [ ] **Step 3 :** `xcodegen generate -q`, puis tests unitaires. Attendu : `** TEST SUCCEEDED **`.
- [ ] **Step 4 :** commit `project.yml`, `UnitTests/`, `FondationMobile.xcodeproj` : `iPad shell: add unit test target`.

### Task 2 : `PadNavigationModel`

**Files :**
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadNavigationModel.swift`
- Test : `apple/Apps/FondationMobile/UnitTests/PadNavigationModelTests.swift`

**Interfaces :**
- Consumes : `MobileRoute`, `MobileScreensRoute`, `MobileSurface`, `MobileScreensNavigationSections.enabled(_:)`, `MobilePullRequest` (`Identifiable`, `Hashable`).
- Produces :

```swift
enum PadTab: String, Hashable, CaseIterable { case chats, bots, pullRequests, issues, usage, settings }

struct PadInspectorState: Equatable { var isOpen = false; var surface: MobileSurface = .diff }

enum PadEntry: Equatable {
    case openThread(String)                 // push, Open thread, notification, deep link
    case draft(projectId: String?)          // New chat, projet ajouté
    case compose                            // ⌘N, bouton New chat
    case screen(MobileScreensRoute)         // mobileScreensPush hors feuille
    case replaceScreen(MobileScreensRoute, root: Bool)
    case replaceTop(threadId: String, instant: Bool)
    case threadNotFound(String)
    case prStartThread(projectId: String, threadId: String?, text: String)
    case openSettings
}

@MainActor @Observable final class PadNavigationModel {
    var tab: PadTab = .chats
    var chatsSelection: MobileRoute?        // .thread ou .draft ; nil = accueil composer
    var chatsPath: [MobileRoute] = []       // pages poussées au-dessus de la sélection (.screen)
    var botSelection: String?
    var pullRequestSelection: MobilePullRequest.ID?
    var issueSelection: AnyHashable?
    var settingsSelection: String?
    var unavailableThreads: Set<String> = []
    private(set) var pendingInsert: (threadId: String?, projectId: String, text: String)?

    func route(_ entry: PadEntry)
    func visibleTabs(hiddenTabsRaw: String) -> [PadTab]
    func applyHiddenTabs(_ hiddenTabsRaw: String)   // repli sur .chats si l'onglet courant est masqué
    func inspector(for threadId: String) -> PadInspectorState
    func setInspector(_ state: PadInspectorState, for threadId: String)
    func toggleInspector(for threadId: String)
    func takePendingInsert(threadId: String?, projectId: String?) -> String?  // nil si la cible ne correspond pas
}
```

- [ ] **Step 1 : écrire les tests** (tous `@MainActor`) :
  - `test_openThread_selectsChatsAndThread` : `route(.openThread("t1"))` depuis `tab = .bots` donne `tab == .chats`, `chatsSelection == .thread("t1")`, `chatsPath == []`.
  - `test_compose_clearsSelection` : après `.openThread("t1")` puis `.compose`, `chatsSelection == nil`, `tab == .chats`.
  - `test_screen_pushesOnTopOfSelection` : `.openThread("t1")` puis `.screen(.terminal(threadId: "t1", terminalId: nil))` donne `chatsPath == [.screen(.terminal(threadId: "t1", terminalId: nil))]`, sélection inchangée.
  - `test_replaceScreen_root_replacesPath` : `.replaceScreen(r, root: true)` donne `chatsPath == [.screen(r)]`.
  - `test_replaceDraftInstant_keepsInspectorState` : sélection `.draft("p")`, `setInspector(.init(isOpen: true, surface: .files), for: "draft:p")`, puis `.replaceTop(threadId: "t2", instant: true)` : `chatsSelection == .thread("t2")` et `inspector(for: "t2") == .init(isOpen: true, surface: .files)`. Clé d'inspecteur d'un brouillon : `"draft:\(projectId ?? "")"`.
  - `test_replaceTopInstant_ignoredWhenNotOnDraft` : sélection `.thread("t1")`, `.replaceTop(threadId: "t2", instant: true)` ne change rien.
  - `test_threadNotFound_clearsSelection` : sélection `.thread("t1")`, `.threadNotFound("t1")` : `chatsSelection == nil`, `unavailableThreads.contains("t1")`. Un `threadNotFound` d'un autre fil ne change pas la sélection.
  - `test_hidingCurrentTab_fallsBackToChats` : `tab = .pullRequests`, `applyHiddenTabs("PRs")` donne `tab == .chats` ; `visibleTabs(hiddenTabsRaw: "PRs,Issues")` vaut `[.chats, .bots, .usage, .settings]`.
  - `test_pendingInsert_onlyForTargetThread` : `.prStartThread(projectId: "p", threadId: "t9", text: "hello")` sélectionne `.thread("t9")` ; `takePendingInsert(threadId: "t1", projectId: "p") == nil` ; `takePendingInsert(threadId: "t9", projectId: "p") == "hello"` ; un second appel rend `nil`. Sans `threadId`, sélection `.draft("p")` et `takePendingInsert(threadId: nil, projectId: "p") == "hello"`.
  - `test_twoModels_independentInspector` : deux modèles, `toggleInspector(for: "t1")` sur le premier ; le second a `inspector(for: "t1").isOpen == false`.
  - `test_openSettings_selectsSettingsTab` : `tab == .settings`.
- [ ] **Step 2 :** tests unitaires. Attendu : échec de compilation, `PadNavigationModel` inconnu.
- [ ] **Step 3 :** implémenter `PadNavigationModel.swift`. `visibleTabs` mappe `MobileScreensNavigationSections.enabled` (`"Chats"`, `"PRs"`, `"Issues"`, `"Usage"`) vers `PadTab` ; `.bots` et `.settings` toujours visibles, ordre de `PadTab.allCases`. Inspecteurs dans un `[String: PadInspectorState]` privé.
- [ ] **Step 4 :** tests unitaires. Attendu : `** TEST SUCCEEDED **`.
- [ ] **Step 5 :** commit : `iPad shell: navigation model with tested routing`.

### Task 3 : `PadRoot` et branchement de l'app

**Files :**
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadRoot.swift`
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadEntryBridge.swift`
- Modify : `apple/Apps/FondationMobile/Sources/FondationMobileApp.swift:67-78`

**Interfaces :**
- Consumes : `PadNavigationModel`, `PadTab`, `PadEntry` (tâche 2).
- Produces :
  - `struct PadRoot: View { init(store: FondationStoreViewModel, voice: VoiceController) }`, qui possède `@State var nav = PadNavigationModel()` et le passe en `.environment(nav)`.
  - `enum PadShell { static var enabled: Bool }` : `userInterfaceIdiom == .pad` et `fondation.pad.newShell` (défaut `true`, lu seulement en `#if DEBUG`, sinon toujours `true`).
  - `struct PadEntryBridge: ViewModifier` : `.onReceive` de `.mobileScreensPush`, `.mobileScreensReplace`, `.mobileB2PushThread`, `.mobileReplaceThread`, `.mobilePRStartThread`, `.mobileScreensProjectAdded`, `.fondationThreadNotFound`, `MobileScreensIPadEvents.openSettingsName`, plus `onOpenURL` (`MobileAppShortcuts.open`, `W4PromptLinks.parse`), chacun traduit en un `nav.route(...)`. Les routes `isSheet` restent des feuilles (`@State screenSheet` dans `PadRoot`). Reprendre la logique de traduction de `MobileNativeRoot` (lignes 160-200 et 419-431) sans la logique de pile.

- [ ] **Step 1 :** `PadRoot.body` : `TabView(selection: $nav.tab)` avec `.tabViewStyle(.sidebarAdaptable)`. Un `Tab(value:)` par `PadTab` visible (`nav.visibleTabs(hiddenTabsRaw:)`, `@AppStorage("fondation.mobile.hiddenTabs")`), titres `Chats`, `Bots`, `Pull requests`, `Issues`, `Usage`, `Settings`, symboles `text.bubble`, `sparkles`, `arrow.triangle.pull`, `exclamationmark.circle`, `chart.bar`, `gearshape`. `Settings` avec `.tabPlacement(.pinned)`. Contenu provisoire : les écrans existants (`MobileChatsListScreen`, `MobileBotsList`, `MobilePullRequestsTab`, `MobileIssuesListContent`, `MobileUsageScreen`, `MobileSettingsTab`) chacun dans un `NavigationStack`. `onChange(of: hiddenTabsRaw)` appelle `nav.applyHiddenTabs`. Toutes les sections masquées : `MobileScreensWorkspaceNoTabs`. Garder `.overlay { MSGlobalVoicePill() }` et les bannières de notices de la racine iPhone.
- [ ] **Step 2 :** dans `FondationMobileApp`, avant la branche `MobileNativeRoot` : `else if PadShell.enabled { PadRoot(store: store, voice: voice) }`.
- [ ] **Step 3 :** build iPad (`xcodebuild build ... name=iPad`) et build iPhone. Attendu : `** BUILD SUCCEEDED **` deux fois.
- [ ] **Step 4 :** parcours simulateur `iPad` : lancer, voir la barre d'onglets en haut, basculer en barre latérale, changer d'onglet, masquer PRs dans Réglages (onglet disparaît), pivoter. Capture avant (drapeau à `false`) et après.
- [ ] **Step 5 :** commit : `iPad shell: PadRoot with sidebar-adaptable tabs`.

## Lot 2 : Chats et fil

### Task 4 : onglet Chats en `NavigationSplitView`

**Files :**
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadChatsTab.swift`
- Modify : `apple/Apps/FondationMobile/Sources/Pad/PadRoot.swift` (onglet Chats)
- Modify : `apple/Apps/FondationMobile/Sources/MobileScreensIPad.swift` (`MobileScreensDetailLink` : état sélectionné)
- Modify : `apple/Apps/FondationMobile/Sources/MobileChatsList.swift:173`, `MobileChatsOrganized.swift:83` (`UIScreen.main`)

**Interfaces :**
- Consumes : `nav.chatsSelection`, `nav.chatsPath`, `nav.route(.openThread / .compose)`.
- Produces :
  - `struct PadChatsTab: View { init(store: FondationStoreViewModel, voice: VoiceController) }`.
  - `EnvironmentValues.mobileScreensSelectedDetail: AnyHashable?` : `MobileScreensDetailLink` affiche un fond de sélection (`MStyle.primary.opacity(0.18)`, coins 10) et le trait `.isSelected` quand `AnyHashable(value) == selected`. Utilisé aussi par les tâches 8 et 9.
  - `struct PadThreadDetail: View { init(store:voice:route: MobileRoute) }` : provisoire ici (affiche `MobileShellView(... embedded: true)` comme aujourd'hui), remplacé par `PadThreadScreen` à la tâche 5.

- [ ] **Step 1 :** `PadChatsTab` = `NavigationSplitView` : colonne `MobileChatsListScreen(store:onOpen:onCompose:sidebar: true)` avec `onOpen` = `nav.route(.openThread($0))`, `onCompose` = `nav.route(.compose)`, environnement `mobileScreensSelectedDetail` = id du fil sélectionné. La ligne ouverte doit être surlignée : si `MobileChatsListScreen` dessine ses lignes sans `MobileScreensDetailLink`, lui ajouter un paramètre `selectedThreadId: String?` et le même fond de sélection.
- [ ] **Step 2 :** détail = `NavigationStack(path: $nav.chatsPath)` dont la racine est : sélection `nil` → `MobileHomeScreen(store:voice:projectId:)` en `.frame(maxWidth: 720)` centré, ou `MobileScreensWorkspaceEmptyDetail(tab: .chats, onNewThread:onAddConnection:)` sans environnement (même condition que `MobileNativeRoot.swift:281`) ; `.thread(id)` dans `unavailableThreads` → `MobileThreadBUnavailableScreen` ; `.thread` d'un bot → `MobileBotPage` ; sinon `PadThreadDetail`. `navigationDestination(for: MobileRoute.self)` pour `.screen` via `MobileScreensDestination`. Envelopper colonne et détail dans `MobileScreensRenderGuard` (titres de la spec 5.4).
- [ ] **Step 3 :** remplacer les deux `UIScreen.main.bounds.width` par une largeur lue avec `.onGeometryChange(for: CGFloat.self)` sur la liste (même formule de marges).
- [ ] **Step 4 :** sections projets dans la barre latérale : dans `PadRoot`, l'onglet Chats devient un `TabSection("Projects")` contenant un `Tab` par projet de `MobileChatsSections` (titre du projet, valeur `PadTab.chats`), qui à la sélection filtre la liste sur ce projet (`@AppStorage` de filtre existant de `MobileChatsOrganized`, ou paramètre `projectId` ajouté à `MobileChatsListScreen`). Limite : 8 projets les plus récents, puis un `Tab("All chats")`. Si `TabSection` par projet s'avère instable sur iOS 18 au parcours (Step 6), garder un seul onglet Chats et noter l'écart dans le commit.
- [ ] **Step 5 :** builds iPad et iPhone.
- [ ] **Step 6 :** parcours `iPad` : ouvrir un fil (ligne surlignée), en ouvrir un autre, `New chat` (accueil centré), pivoter avec un fil ouvert (fil et sélection conservés), Split View 1/3 (repli en pile, retour natif). Captures.
- [ ] **Step 7 :** commit : `iPad shell: Chats split view with selected row`.

### Task 5 : `PadThreadScreen` et mode `padChrome` de `MobileShellView`

**Files :**
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadThreadScreen.swift`
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadThreadChrome.swift`
- Modify : `apple/Apps/FondationMobile/Sources/MobileShell.swift` (`init`, `bodyCore`, toolbar, bouton d'envoi)
- Modify : `apple/Apps/FondationMobile/Sources/Pad/PadChatsTab.swift` (`PadThreadDetail` → `PadThreadScreen`)

Décision : le fil iPad réutilise `MobileShellView` dans un mode dédié plutôt que d'extraire timeline et composer (2 743 lignes, état partagé). En mode `padChrome`, `bodyCore` ne rend que `mainColumn` : pas de barre latérale, pas d'inspecteur, pas de `ZStack` d'overlays. Sans `padChrome`, le code iPhone est inchangé.

**Interfaces :**
- Consumes : `PadNavigationModel.inspector(for:)`, `toggleInspector(for:)`, `takePendingInsert(threadId:projectId:)`.
- Produces :

```swift
@MainActor @Observable final class PadThreadChrome {
    var showModelPicker = false
    var showDetails = false
    var showAttachTray = false
    var inspector: PadInspectorState = .init()   // miroir de nav pour ce fil
    var title = ""; var subtitle = ""           // écrits par MobileShellView
}
struct PadThreadScreen: View { init(store: FondationStoreViewModel, voice: VoiceController, route: MobileRoute) }
// MobileShellView : nouveau paramètre
var padChrome: PadThreadChrome? = nil
```

- [ ] **Step 1 :** `MobileShellView` : si `padChrome != nil`, `bodyCore` rend `mainColumn(width:)` seul, centré, `.frame(maxWidth: 760)`, largeur passée par `.onGeometryChange` (pas de `GeometryReader`). Les états `showModelPicker`, `showDetails`, `showAttachTray`, `showRightPanel`, `rightSurface` sont lus et écrits via `padChrome` (bindings calculés) ; les overlays correspondants ne sont pas rendus. `MobileShellView` écrit `padChrome.title` / `subtitle` (titre du fil ; projet · branche).
- [ ] **Step 2 :** `PadThreadScreen` crée `@State chrome = PadThreadChrome()`, synchronise `chrome.inspector` avec `nav` (clé `threadId` ou `"draft:<projectId>"`), et pose :
  - `.navigationTitle(chrome.title)`, `.navigationSubtitle(chrome.subtitle)` (iOS 26 sous `if #available`, sinon sous-titre dans un `ToolbarItem(placement: .principal)`) ;
  - `ToolbarItemGroup(placement: .topBarTrailing)` : `Menu` modèle (options et binding existants de `MobileModelPicker`, en `.popover` si le menu natif ne suffit pas), bouton Details (`.popover { MobileThreadDetails(store:) }`), bouton Inspecteur `sidebar.right` (`⌘⌥I`).
- [ ] **Step 3 :** plateau de pièces jointes en `.popover` ancré au bouton `+` du composer quand `padChrome != nil` (`mobileAttachmentTraySheet` reste pour l'iPhone).
- [ ] **Step 4 :** `⌘↩` envoie (`.keyboardShortcut(.return, modifiers: .command)` sur le bouton d'envoi), `Esc` interrompt (`.keyboardShortcut(.escape)` sur l'action d'interruption existante) ; `dropDestination(for: URL.self)` sur la colonne, vers `ingest`.
- [ ] **Step 5 :** texte en attente : `.task(id: threadKey)` dans `PadThreadScreen` appelle `nav.takePendingInsert(...)` une fois le composer monté et poste `.fondationAddToChat` avec le texte. Supprimer le `asyncAfter(0.8)` de la branche iPad.
- [ ] **Step 6 :** builds iPad et iPhone.
- [ ] **Step 7 :** parcours `iPad` : envoyer avec `⌘↩`, ouvrir modèle / Details / pièces jointes (popovers ancrés, aucun voile), glisser un fichier depuis Fichiers en Split View, pivoter en tapant (brouillon conservé), `Start a thread` depuis une PR (texte inséré dans le bon fil). Parcours `iPhone` court : accueil, fil, panneau de travail. Captures.
- [ ] **Step 8 :** commit : `iPad shell: thread screen with native toolbar and popovers`.

## Lot 3 : inspecteur

### Task 6 : `.inspector` natif

**Files :**
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadInspector.swift`
- Modify : `apple/Apps/FondationMobile/Sources/Pad/PadThreadScreen.swift`
- Modify : `apple/Apps/FondationMobile/Sources/MobilePanels.swift` (Side Chat)

**Interfaces :**
- Consumes : `PadThreadChrome.inspector`, `MobileRightPanel(store:surface:maximized:detailsActive:terminalActive:onToggleDetails:onToggleTerminal:onClose:onQuote:docked:)`, `MobileScreensInspectorThreadPane(store:threadId:)`.
- Produces : `struct PadInspector: View { init(store:, state: Binding<PadInspectorState>, onQuote: (String) -> Void) }`.

- [ ] **Step 1 :** `PadInspector` : `Picker` segmenté sur `MobileSurface.allCases` en tête, puis `MobileRightPanel(... docked: true)` avec `surface` lié à `state.surface`, `onClose` = `state.isOpen = false`. `MobileScreensRenderGuard(zone: "inspector", title: "The inspector couldn't be displayed", exit: ("Close inspector", ...))`.
- [ ] **Step 2 :** surface `.sideChat` : si `MobileRightPanel` n'a pas déjà un fil latéral, y afficher `MobileScreensInspectorThreadPane` pour le fil latéral choisi ; `MobileScreensInspectorThread.shared` n'est plus lu quand `PadShell.enabled`.
- [ ] **Step 3 :** dans `PadThreadScreen`, `.inspector(isPresented: $chrome.inspector.isOpen) { PadInspector(...).inspectorColumnWidth(min: 320, ideal: 400, max: 720) }`, attaché à la vue du détail (pas au `NavigationSplitView`). `⌘⌥1` à `⌘⌥7` : boutons cachés dans la toolbar (ou `.commands` de la tâche 10) qui ouvrent l'inspecteur sur `MobileSurface.allCases[n]`.
- [ ] **Step 4 :** builds iPad et iPhone.
- [ ] **Step 5 :** parcours `iPad` : ouvrir l'inspecteur (`⌘⌥I`), changer de surface, redimensionner, pivoter (ouvert, même surface), Split View 1/3 (présenté en feuille), changer de fil puis revenir (état retrouvé), colonne liste jamais recouverte. Captures.
- [ ] **Step 6 :** commit : `iPad shell: native inspector with per-thread state`.

## Lot 4 : autres onglets et multitâche

### Task 7 : onglet Bots

**Files :**
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadBotsTab.swift`
- Modify : `apple/Apps/FondationMobile/Sources/MobileBotsList.swift` (lignes en `MobileScreensDetailLink`)
- Modify : `apple/Apps/FondationMobile/Sources/MobileBotPage.swift` (`regularBody` : branche compacte morte)
- Modify : `apple/Apps/FondationMobile/Sources/MobileBotSettingsTab.swift:137` (bouton Save)

**Interfaces :**
- Consumes : `nav.botSelection`, `mobileScreensOpenDetail`, `mobileScreensSelectedDetail`.
- Produces : `struct PadBotsTab: View { init(store:) }`.

- [ ] **Step 1 :** `NavigationSplitView` : colonne `MobileBotsList(store:)` avec `mobileScreensOpenDetail` qui écrit `nav.botSelection` ; détail `MobileBotPage(store:botId:)` ou `MobileScreensWorkspaceEmptyDetail` adapté (« Select a bot »). Les lignes de bots passent par `MobileScreensDetailLink(value: bot.id)` (sur iPhone sans opener, c'est toujours un `NavigationLink`).
- [ ] **Step 2 :** retirer le bouton retour compact inatteignable de `regularBody.topBar`. Persona : enregistrement automatique (même mécanisme que `MobileBotProfile.swift:410`), bouton Save retiré.
- [ ] **Step 3 :** builds iPad et iPhone ; parcours `iPad` (sélection surlignée, rotation sur une page bot sans rechargement, persona enregistrée sans Save) et `iPhone` (page bot inchangée).
- [ ] **Step 4 :** commit : `iPad shell: Bots split view, autosaved persona`.

### Task 8 : Pull requests, Issues, Usage

**Files :**
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadPullRequestsTab.swift`
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadIssuesTab.swift`
- Modify : `apple/Apps/FondationMobile/Sources/Pad/PadRoot.swift`

**Interfaces :**
- Consumes : `nav.pullRequestSelection`, `nav.issueSelection`, `MobilePRDetailScreen(store:summary:)`, `MobileIssueRoute`.
- Produces : `PadPullRequestsTab(store:)`, `PadIssuesTab(store:)`.

- [ ] **Step 1 :** `PadPullRequestsTab` : `NavigationSplitView`, colonne = contenu de liste de `MobilePullRequestsTab` (réutiliser la vue de liste sans son `MobileScreensIPadChatsSplit`, en l'extrayant si besoin dans `MobilePRList.swift`), opener écrit `nav.pullRequestSelection`, sélection en environnement ; détail `MobilePRDetailScreen` de la PR choisie ou « Select a pull request ». Même structure pour `PadIssuesTab` avec `MobileIssuesListContent` et `MobileIssueRoute`.
- [ ] **Step 2 :** onglet Usage : `NavigationStack { MobileUsageScreen(store:) }`, sans split.
- [ ] **Step 3 :** builds ; parcours `iPad` (PR surlignée, `Start a thread` bascule sur Chats avec le texte, issue surlignée, Usage).
- [ ] **Step 4 :** commit : `iPad shell: pull request and issue split views`.

### Task 9 : Réglages

**Files :**
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadSettingsTab.swift`
- Modify : `apple/Apps/FondationMobile/Sources/Pad/PadRoot.swift`

**Interfaces :**
- Consumes : `nav.settingsSelection`, les `MobileScreensDetailLink(value: String)` de `MobileSettingsHome.swift` et `MobileSettingsKit.swift`, la destination de page utilisée aujourd'hui par `MobileSettingsTab` (`MobileNativeTabs.swift:466-560`).
- Produces : `PadSettingsTab(store:)`.

- [ ] **Step 1 :** `NavigationSplitView` : colonne = accueil des réglages (`MobileSettingsHome`), opener écrit `nav.settingsSelection` ; détail = `NavigationStack` dont la racine est la page du titre choisi (même résolution titre → page que `MobileSettingsTab`), ou « Select a setting ». Pas de `onClose` : les réglages sont un onglet.
- [ ] **Step 2 :** `.openSettings` (tâche 2) mène ici ; `MobileScreensRenderGuard` de la colonne garde la sortie « Open settings ».
- [ ] **Step 3 :** builds ; parcours `iPad` (page surlignée, rotation dans une page, sous-page poussée puis retour).
- [ ] **Step 4 :** commit : `iPad shell: settings split view`.

### Task 10 : fenêtres, raccourcis, pointeur

**Files :**
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadCommands.swift`
- Create : `apple/Apps/FondationMobile/Sources/Pad/PadWindows.swift`
- Modify : `apple/Apps/FondationMobile/Sources/FondationMobileApp.swift`
- Modify : `apple/Apps/FondationMobile/project.yml` (`INFOPLIST_KEY_UIApplicationSupportsMultipleScenes: YES` si absent)
- Modify : présentations « Save or share » relevées par l'audit (`docs/audits/2026-12-17-ui-audit-ios.md`, ligne 328)

**Interfaces :**
- Consumes : `PadRoot`, `PadNavigationModel.route(.openThread)`.
- Produces :
  - `struct PadThreadWindowValue: Codable, Hashable { let threadId: String }`.
  - `WindowGroup(for: PadThreadWindowValue.self) { $v in PadRoot(store:voice:initialThread: v?.threadId) }` ; `PadRoot` gagne `initialThread: String? = nil`, routé à l'apparition.
  - `struct PadCommands: Commands` (ou boutons `.keyboardShortcut` dans `PadRoot` si `.commands` n'est pas pris par iPadOS 18 pour ce cas).

- [ ] **Step 1 :** menu contextuel des lignes de fil (iPad) : « Open in New Window » → `openWindow(value: PadThreadWindowValue(threadId:))` ; `.draggable(PadThreadWindowValue)` sur la ligne pour la glisser hors de l'app.
- [ ] **Step 2 :** raccourcis : `⌘N` (`route(.compose)`), `⌘F` (focus du champ de recherche de la liste active), `⌘1` à `⌘6` (`nav.tab` sur `visibleTabs`, ignoré si l'index n'existe pas), `⌘⌥I` (déjà posé tâche 5).
- [ ] **Step 3 :** `.hoverEffect(.highlight)` sur les lignes de `MobileScreensDetailLink` et des listes de fils, `.hoverEffect()` sur les boutons de toolbar faits main restants dans `Pad/`.
- [ ] **Step 4 :** présentations UIKit (« Save or share », partage) : partir de la scène de la vue (`UIWindowScene` du `view.window`, ou présentation SwiftUI `.sheet`/`ShareLink`), jamais de `connectedScenes.first`.
- [ ] **Step 5 :** builds ; parcours `iPad` : deux fenêtres Stage Manager sur deux fils (inspecteurs indépendants), glisser une ligne pour ouvrir une fenêtre, tous les raccourcis au clavier matériel du simulateur, hover au pointeur, partage depuis la 2e fenêtre (feuille dans la bonne fenêtre). Captures.
- [ ] **Step 6 :** commit : `iPad shell: multiple windows, shortcuts, hover`.

## Lot 5 : nettoyage

### Task 11 : retrait du layout fait main

**Files :**
- Modify : `apple/Apps/FondationMobile/Sources/MobileScreensIPad.swift`
- Modify : `apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift`
- Modify : `apple/Apps/FondationMobile/Sources/MobileNativeTabs.swift`
- Modify : `apple/Apps/FondationMobile/Sources/MobileShell.swift`
- Modify : `apple/Apps/FondationMobile/Sources/Pad/PadRoot.swift` (`PadShell`)
- Modify : `scripts/file-size-baseline.txt` (`scripts/check-file-size.sh --update` si `MobileShell.swift` ou `MobileNativeRoot.swift` a rétréci)

- [ ] **Step 1 :** supprimer `PadShell` et le drapeau `fondation.pad.newShell` ; `FondationMobileApp` teste seulement `userInterfaceIdiom == .pad`.
- [ ] **Step 2 :** supprimer `MobileScreensIPadChatsSplit`, `MobileScreensSplitInfo` et `mobileScreensSplit`, `MobileScreensSidebarToggleButton`, `MobileScreensSidebarToggleItem`, `MobileScreensPaneDivider`, `MobileScreensInspectorDivider`, `MobileScreensIPad.split` et `sidebarWidth`, `MobileDockInset` et `MobileTabDock` s'ils ne servent qu'à l'iPad. Garder `MobileScreensDetailLink`, `MobileScreensRenderGuard`, `MobileScreensWorkspaceEmptyDetail`, `MobileScreensWorkspaceNoTabs`, `MobileScreensSidebarListEmpty`.
- [ ] **Step 3 :** dans `MobileNativeRoot`, `MobileNativeTabs` et `MobileShell`, retirer les branches `isPad`, `split`, `dockedInspector`, `showSidebarPinned`, `padSidebarHidden`, `padNewThreadContent` et le chemin `MobileScreensInspectorThread` iPad. Sur iPhone, `isPad` vaut toujours `false` : chaque branche retirée garde sa partie `false`.
- [ ] **Step 4 :** supprimer les lectures des clés `fondation.ipad.sidebarVisible` et `fondation.ipad.inspectorWidth`.
- [ ] **Step 5 :** vérifications :
  - `grep -rn "UIScreen.main\|MobileScreensIPad.split\|fondation.ipad\." apple/Apps/FondationMobile/Sources/Pad` : aucun résultat ;
  - `grep -rn "GeometryReader" apple/Apps/FondationMobile/Sources/Pad` : aucun résultat ;
  - `scripts/check-file-size.sh` et `scripts/check-debug-hooks.sh` : succès ;
  - `git diff --stat <commit de la tâche 1>..HEAD -- apple/Apps/FondationMobile/Sources ':!apple/Apps/FondationMobile/Sources/Pad'` : plus de suppressions que d'ajouts ;
  - tests unitaires, builds iPad et iPhone.
- [ ] **Step 6 :** parcours complet `iPad` (critères de la spec, section 8 : rotation, Split View 1/3 et 2/3, Stage Manager, deux fenêtres, ligne surlignée partout, aucun bouton sur un titre, aucun voile invisible) et parcours `iPhone` (accueil, liste des chats, fil, panneau, bot, PR, réglages) avec captures avant/après. Arrêter les deux simulateurs.
- [ ] **Step 7 :** commit : `iPad shell: remove hand-built split layout`.
