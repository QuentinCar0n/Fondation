# Fondation Android, vague 1 : plan d'implémentation

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Une app Android Kotlin (vague 1) qui s'appaire à un `fondationd`, se connecte par Fondation Connect, affiche l'accueil, la liste et le fil en direct, répond aux approbations et reçoit les push FCM.

**Architecture:** Projet Gradle `android/` avec deux modules : `:core-bindings` (bibliothèque Android qui embarque la `.so` du cœur et ses bindings uniffi) et `:app` (une activity Compose). Un `FondationRepository` unique enveloppe `FondationClient` derrière une interface `CoreClient` et publie des `StateFlow` ; un ViewModel par écran. Côté serveur, `services/account` apprend à stocker la plateforme du jeton et à envoyer par FCM HTTP v1.

**Tech Stack:** Kotlin 2.1.21, Gradle 8.14, Android Gradle Plugin (dernière version stable compatible Gradle 8.14 et `compileSdk` 36), Jetpack Compose (BOM), Material 3 Expressive, Navigation Compose, CameraX, ML Kit Barcode, Firebase Messaging, JNA 5.17.0 (AAR), kotlinx-coroutines 1.10.2, cargo-ndk 4.1.2, Go (service de compte).

**Spec:** `docs/superpowers/specs/2026-12-21-android-app-design.md` (et le spec parent `2026-12-20-android-windows-core-design.md`).

## Global Constraints

- `minSdk` 31, `targetSdk` 36, `compileSdk` 36. ABIs : `arm64-v8a`, `x86_64`.
- Package et `applicationId` : `app.fondation.android`. Namespace du module cœur : `app.fondation.core`.
- Material 3 Expressive, accents indigo Fondation, couleurs dynamiques désactivées.
- Une seule activity (`MainActivity`), Navigation Compose. Injection à la main (`AppGraph`), pas de Hilt.
- Un seul `FondationClient` par processus, dossier de données `context.filesDir/fondation`.
- Les rappels du cœur (`ClientObserver.onEvent`, `Logger.log`) ne bloquent jamais et n'appellent jamais le client.
- Aucun secret dans le dépôt : `google-services.json` et le compte de service Firebase passent par des secrets (CI) et Key Vault (service). Le build doit réussir sans `google-services.json` (push désactivé).
- Tests e2e de compte : adresses `@fondation-test.invalid` uniquement, la clé de test mail n'est jamais affichée ni committée.
- Tout le développement et tous les builds se font sur `fondev-linux`, jamais sur le Mac.
- Règles d'écriture : jamais de tiret cadratin, jamais de ligne d'attribution Claude dans les commits. Commits : chemins explicites, jamais `git add -A`.
- Branche : `feat/android-app`, créée depuis `origin/feat/client-core`.

## Review Focus

1. **Process tué puis relancé, ou rotation** : l'app rouvre sur le même écran, sans créer un second `FondationClient` (le cœur refuse deux clients sur un même dossier). Test : `FondationRepositoryTest.secondInitReusesClient` (Task 3) et `ThreadViewModelTest.restoresThreadIdFromSavedState` (Task 6).
2. **Approbation venue du cache** (`cached = true`) : la carte s'affiche mais ses boutons sont désactivés tant que l'élément n'est pas confirmé en direct. Test : `ThreadViewModelTest.cachedApprovalIsNotActionable` (Task 6).
3. **Double tap sur Envoyer, ou relance après erreur réseau** : un seul message côté démon, grâce au même `idempotencyKey`. Test : `ThreadViewModelTest.retryReusesIdempotencyKey` (Task 6).
4. **`PartialCreate` à la création** : la conversation existe quand même, l'app ouvre le fil au lieu d'afficher une erreur. Test : `HomeViewModelTest.partialCreateOpensThread` (Task 5).
5. **Fil occupé** (`Server(400)` « thread is busy ») : message clair, texte du composer conservé. Test : `ThreadViewModelTest.busyThreadKeepsDraft` (Task 6).

---

### Task 1: Projet Gradle Android et module `:core-bindings` en AAR

**Files:**
- Create: `android/settings.gradle.kts`, `android/build.gradle.kts`, `android/gradle.properties`, `android/gradle/libs.versions.toml`
- Move: wrapper Gradle de `android/core-bindings/` vers `android/` (`gradlew`, `gradlew.bat`, `gradle/wrapper/*`)
- Delete: `android/core-bindings/settings.gradle.kts`
- Modify: `android/core-bindings/build.gradle.kts` (plugin `com.android.library`)
- Modify: `android/core-bindings/src/test/kotlin/SmokeTest.kt` (inchangé sauf package si besoin)
- Create: `scripts/client-core/build-android.sh`
- Modify: `.github/workflows/ci.yml` (job `client-core-android`)
- Modify: `android/core-bindings/.gitignore` (ajouter `src/main/jniLibs/`), déplacer les entrées générales dans `android/.gitignore`

**Interfaces:**
- Produces: module Gradle `:core-bindings`, namespace `app.fondation.core`, qui expose le package Kotlin `uniffi.fondation_client_core` (tous les types du cœur) et embarque `jniLibs/{arm64-v8a,x86_64}/libfondation_client_core.so`.
- Produces: `scripts/client-core/build-android.sh [debug|release]` : construit la `.so` pour les deux ABIs dans `android/core-bindings/src/main/jniLibs/`, puis génère les bindings Kotlin dans `android/core-bindings/src/main/kotlin` via `gen-bindings.sh kotlin`.

- [ ] **Step 1:** Écrire `build-android.sh` : `cargo ndk -t arm64-v8a -t x86_64 -o android/core-bindings/src/main/jniLibs build --locked -p fondation-client-core` (`--release` si `release`), puis `scripts/client-core/gen-bindings.sh kotlin android/core-bindings/src/main/kotlin`.
- [ ] **Step 2:** Convertir `core-bindings` en `com.android.library` : `namespace = "app.fondation.core"`, `minSdk 31`, `compileSdk 36`, `implementation("net.java.dev.jna:jna:5.17.0@aar")`, `implementation(kotlinx-coroutines-core 1.10.2)`, `testImplementation("net.java.dev.jna:jna:5.17.0")`. Les tests unitaires JVM gardent la propriété `jna.library.path` (même logique `-PcoreLibDir` qu'aujourd'hui) via `testOptions.unitTests.all { systemProperty(...) }`.
- [ ] **Step 3:** Root `android/settings.gradle.kts` : `rootProject.name = "fondation-android"`, `include(":core-bindings")` (`:app` arrive en Task 2).
- [ ] **Step 4:** Lancer sur fondev-linux : `scripts/client-core/build-android.sh && (cd android && ./gradlew :core-bindings:testDebugUnitTest :core-bindings:assembleRelease --no-daemon)`. Attendu : `SmokeTest` PASS, et `unzip -l android/core-bindings/build/outputs/aar/core-bindings-release.aar` liste `jni/arm64-v8a/libfondation_client_core.so` et `jni/x86_64/libfondation_client_core.so`.
- [ ] **Step 5:** CI `client-core-android` : remplacer l'étape `cargo ndk ... build` et l'étape gradle par `scripts/client-core/build-android.sh` puis `cd android && ./gradlew :core-bindings:testDebugUnitTest :core-bindings:assembleRelease --no-daemon`. Ajouter `actions/setup-java` avant, et le SDK Android (`android-actions/setup-android@v3`). Pousser et vérifier que le job passe.
- [ ] **Step 6:** Commit (`android/`, `scripts/client-core/build-android.sh`, `.github/workflows/ci.yml`).

### Task 2: Module `:app`, thème Fondation et stockage sécurisé

**Files:**
- Create: `android/app/build.gradle.kts`, `android/app/src/main/AndroidManifest.xml`
- Create: `android/app/src/main/kotlin/app/fondation/android/{FondationApp.kt, AppGraph.kt, MainActivity.kt}`
- Create: `android/app/src/main/kotlin/app/fondation/android/ui/theme/{Color.kt, Theme.kt, Type.kt}`
- Create: `android/app/src/main/kotlin/app/fondation/android/data/KeystoreSecureStore.kt`
- Create: `android/app/src/main/kotlin/app/fondation/android/ui/Routes.kt`
- Test: `android/app/src/androidTest/kotlin/app/fondation/android/data/KeystoreSecureStoreTest.kt`
- Modify: `android/settings.gradle.kts` (`include(":app")`)

**Interfaces:**
- Produces: `class KeystoreSecureStore(context: Context) : SecureStore` : valeurs chiffrées AES-256-GCM avec une clé Android Keystore (alias `fondation.secure_store`), stockées dans les `SharedPreferences` `fondation_secure` (IV + texte chiffré en Base64). `get` renvoie `null` si la valeur est absente ou indéchiffrable.
- Produces: `object Routes { const val HOME = "home"; const val CHATS = "chats"; const val THREAD = "thread/{threadId}"; const val PAIRING = "pairing"; const val MACHINE = "machine"; fun thread(id: String): String }`
- Produces: `@Composable fun FondationTheme(content: @Composable () -> Unit)` : `MaterialExpressiveTheme`, schéma clair et sombre dérivé d'un indigo Fondation (couleur primaire `#4F46E5`), sans couleurs dynamiques.
- Produces: `class AppGraph(context: Context)` créé une fois dans `FondationApp.onCreate`, accessible via `(application as FondationApp).graph`. Il expose `secureStore`, et en Task 3 `repository`.

- [ ] **Step 1:** Écrire `KeystoreSecureStoreTest` (instrumenté) : `setThenGetReturnsValue`, `removeThenGetReturnsNull`, `valueIsNotStoredInClear` (la chaîne brute des prefs ne contient pas la valeur), `survivesNewInstance`.
- [ ] **Step 2:** Lancer sur l'émulateur de fondev-linux (Task 10 décrit son démarrage ; d'ici là `scripts/android/emulator.sh start` minimal dans cette task : AVD `fondation-api34-x86_64`, image `system-images;android-34;google_apis;x86_64`, `-no-window -gpu swiftshader_indirect`). Attendu : FAIL (classe absente).
- [ ] **Step 3:** Implémenter `KeystoreSecureStore`, le thème, `Routes`, `MainActivity` (NavHost avec écrans vides par route), `FondationApp`, `AppGraph`. Manifest : permission `INTERNET`, `CAMERA`, `POST_NOTIFICATIONS`.
- [ ] **Step 4:** `./gradlew :app:connectedDebugAndroidTest` : PASS. `./gradlew :app:assembleDebug` : PASS.
- [ ] **Step 5:** Commit.

### Task 3: `FondationRepository` et interface `CoreClient`

**Files:**
- Create: `android/app/src/main/kotlin/app/fondation/android/data/{CoreClient.kt, UniffiCoreClient.kt, FondationRepository.kt, UiError.kt}`
- Test: `android/app/src/test/kotlin/app/fondation/android/data/{FakeCoreClient.kt, FondationRepositoryTest.kt}`
- Modify: `AppGraph.kt` (crée le repository)

**Interfaces:**
- Consumes: types `uniffi.fondation_client_core.*` (Task 1), `KeystoreSecureStore` (Task 2).
- Produces: `interface CoreClient` : mêmes méthodes que `FondationClient`, utilisées par l'app (`connectionState`, `attach`, `refreshShell`, `shell`, `start`, `stop`, `pair`, `resumePairing`, `openThread`, `timeline`, `sendMessage`, `createThread`, `answerApproval`, `answerQuestion`, `interrupt`, `accountRequestCode`, `accountSignInWithCode`, `accountMachines`, `attachViaConnect`, `accountSignOut`, `registerPushToken`), mêmes signatures. `UniffiCoreClient` délègue à `FondationClient`.
- Produces: `class FondationRepository(clientFactory: (ClientObserver) -> CoreClient, scope: CoroutineScope)` avec :
  - `val connection: StateFlow<ConnectionState>`
  - `val shell: StateFlow<ShellView?>`
  - `fun timeline(threadId: String): StateFlow<List<TimelineItemView>>` (une entrée par fil, rafraîchie sur `TimelineDelta(threadId)`)
  - `val approvals: SharedFlow<Pair<String, String>>` (`threadId`, `requestId`)
  - `val notices: SharedFlow<String>`
  - `suspend fun <T> call(block: suspend CoreClient.() -> T): Result<T>` qui traduit `ClientException` en `UiError`.
  - `fun ensureStarted()` : appelle `start()` si un endpoint est enregistré (`SecureStore` clé `current_endpoint` non nulle).
- Produces: `sealed interface UiError { Network; Unauthorized; Revoked; Busy; ThreadClosed; RootChanged; Trust(detail); PartialCreate(threadId, runId, idempotencyKey); Server(code, detail); Other(detail) }`. `Server(400, detail)` dont `detail` contient `thread is busy` devient `Busy`.
- L'observateur fait seulement `tryEmit`/`value =` puis lance les relectures (`shell()`, `timeline()`) dans `scope` sur `Dispatchers.IO` : jamais d'appel au client depuis `onEvent`.
- Le client est créé paresseusement une seule fois, hors thread principal.

- [ ] **Step 1:** Écrire `FondationRepositoryTest` avec `FakeCoreClient` : `connectionEventUpdatesFlow`, `shellChangedRereadsShell`, `timelineDeltaRereadsOnlyThatThread`, `approvalRequestedEmits`, `busyServerErrorMapsToBusy`, `partialCreateMapsWithIds`, `secondInitReusesClient` (factory appelée une seule fois), `observerDoesNotCallClientOnCallbackThread` (le fake échoue si un appel arrive pendant `onEvent`).
- [ ] **Step 2:** `./gradlew :app:testDebugUnitTest --tests '*FondationRepositoryTest*'` : FAIL.
- [ ] **Step 3:** Implémenter `CoreClient`, `UniffiCoreClient`, `UiError`, `FondationRepository`.
- [ ] **Step 4:** Même commande : PASS.
- [ ] **Step 5:** Commit.

### Task 4: Appairage local et connexion Fondation Connect

**Files:**
- Create: `android/app/src/main/kotlin/app/fondation/android/ui/pairing/{PairingScreen.kt, PairingViewModel.kt, QrScanner.kt, ConnectSignIn.kt}`
- Test: `android/app/src/test/kotlin/app/fondation/android/ui/pairing/PairingViewModelTest.kt`

**Interfaces:**
- Consumes: `FondationRepository.call`, `CoreClient.pair/resumePairing/accountRequestCode/accountSignInWithCode/accountMachines/attachViaConnect/start`.
- Produces: `class PairingViewModel(repo: FondationRepository, accountUrl: String)` avec `state: StateFlow<PairingState>` et actions `onLink(link: String)`, `onCode(code: String)`, `onEmail(email: String)`, `onEmailCode(code: String)`, `onMachine(machineId: String)`.
- Produces: `sealed interface PairingState { Idle; Working; WaitingApproval(verificationCode: String); EmailCodeSent(email: String); ChooseMachine(machines: List<MachineView>); Done; Failed(error: UiError) }`.
- `accountUrl` vient de `BuildConfig.ACCOUNT_URL`, par défaut `https://fondation-account.bluesky-d9367e29.westus3.azurecontainerapps.io`.
- Un code saisi à la main est transformé en lien `fondation://pair?...` avec la même forme que le QR (reprendre la forme utilisée par l'app iPhone, `apple/Apps/FondationMobile/Sources/MobilePairing*.swift`).
- `PendingApproval` : le ViewModel rappelle `resumePairing(requestId)` toutes les 2 s, jusqu'à 2 min, puis `Failed(Other("timeout"))`.
- Après `Paired` ou `attachViaConnect` : `start()`, puis `Done` et navigation vers `Routes.HOME`.
- `QrScanner` : CameraX `PreviewView` + ML Kit `BarcodeScanning` (format QR), ne garde que les valeurs qui commencent par `fondation://pair`.
- `deviceName` envoyé à `accountSignInWithCode` : `Build.MODEL`.

- [ ] **Step 1:** Écrire `PairingViewModelTest` : `pairedLinkStartsAndGoesDone`, `pendingApprovalPollsUntilPaired`, `pendingApprovalTimesOutAfterTwoMinutes` (temps virtuel), `emailFlowRequestsCodeThenListsMachines`, `machineChoiceAttachesAndStarts`, `networkErrorShowsFailedAndAllowsRetry`, `nonPairQrValueIsIgnored`.
- [ ] **Step 2:** Lancer, FAIL. **Step 3:** implémenter ViewModel puis écrans. **Step 4:** PASS. **Step 5:** Commit.

### Task 5: Accueil et liste des conversations

**Files:**
- Create: `android/app/src/main/kotlin/app/fondation/android/ui/home/{HomeScreen.kt, HomeViewModel.kt}`
- Create: `android/app/src/main/kotlin/app/fondation/android/ui/chats/{ChatsScreen.kt, ChatsViewModel.kt}`
- Test: `android/app/src/test/kotlin/app/fondation/android/ui/home/HomeViewModelTest.kt`, `.../ui/chats/ChatsViewModelTest.kt`

**Interfaces:**
- Consumes: `FondationRepository.shell`, `.connection`, `.call { createThread(...) }`, `.call { refreshShell() }`.
- Produces: `HomeViewModel` : `state: StateFlow<HomeState(projects: List<ProjectView>, selectedProjectId: String?, draft: String, sending: Boolean, error: UiError?)>`, actions `onDraft(String)`, `onProject(String)`, `send()`, et `openThread: SharedFlow<String>`.
- `send()` : `createThread(projectId, providerInstanceId, text, threadId = null, SendOptions(idempotencyKey = clé gardée tant que le brouillon ne change pas))`. `providerInstanceId` : celui par défaut du shell ; s'il n'est pas exposé par `ShellView`, utiliser `"claude"` et noter la limite dans le ledger. Succès ou `PartialCreate` : émettre `threadId` sur `openThread` et vider le brouillon.
- Produces: `ChatsViewModel` : `state: StateFlow<ChatsState(groups: List<ProjectGroup(project: ProjectView, threads: List<ThreadView>)>, refreshing: Boolean)>`, `refresh()`. Fils triés par `updatedAtMs` décroissant. Badge par `status` : `running`/`starting`/`compacting` = en cours, `awaiting_input`/`awaiting_checkpoint` = attente, autre = rien.
- Accueil : champ centré, sélecteur de projet, avatar en haut à droite vers `Routes.CHATS`, indicateur de connexion.

- [ ] **Step 1:** Écrire les tests : `HomeViewModelTest.sendCreatesThreadAndEmitsId`, `partialCreateOpensThread`, `retryAfterNetworkErrorReusesIdempotencyKey`, `editingDraftRenewsIdempotencyKey`, `emptyDraftDoesNotSend` ; `ChatsViewModelTest.groupsByProjectSortedByUpdate`, `statusMapsToBadge`, `refreshCallsRefreshShell`.
- [ ] **Step 2:** FAIL. **Step 3:** implémenter. **Step 4:** PASS. **Step 5:** Commit.

### Task 6: Écran du fil

**Files:**
- Create: `android/app/src/main/kotlin/app/fondation/android/ui/thread/{ThreadScreen.kt, ThreadViewModel.kt, TimelineRow.kt, ApprovalCard.kt, QuestionCard.kt, Composer.kt}`
- Test: `android/app/src/test/kotlin/app/fondation/android/ui/thread/ThreadViewModelTest.kt`

**Interfaces:**
- Consumes: `FondationRepository.timeline(threadId)`, `.shell`, `.call { openThread/sendMessage/answerApproval/answerQuestion/interrupt }`.
- Produces: `class ThreadViewModel(repo: FondationRepository, savedState: SavedStateHandle)` (clé `threadId`) : `state: StateFlow<ThreadState(items: List<TimelineItemView>, running: Boolean, draft: String, sending: Boolean, error: UiError?)>`, actions `onDraft`, `send()`, `stop()`, `approve(requestId: String, approve: Boolean)`, `answer(requestId: String, text: String)`.
- `running` : `status` du fil dans le shell parmi `starting`, `running`, `awaiting_input`, `compacting`, `awaiting_checkpoint`.
- `send()` : même règle d'idempotence que l'accueil. `Busy` : garder le brouillon et afficher « Le fil est occupé, réessaie à la fin du tour. »
- Cartes d'approbation et de question : actives seulement si `pending && !cached`.
- Texte en direct : `streaming = true` affiche un curseur ; la liste reste collée en bas tant que l'utilisateur n'a pas remonté.
- Rendu du texte : Markdown simple (paragraphes, code, listes) via une bibliothèque Compose Markdown ; le rendu riche complet est en vague 2.

- [ ] **Step 1:** Écrire `ThreadViewModelTest` : `opensThreadOnInit`, `restoresThreadIdFromSavedState`, `cachedApprovalIsNotActionable`, `liveApprovalApprovesOnce`, `retryReusesIdempotencyKey`, `busyThreadKeepsDraft`, `stopCallsInterrupt`, `runningFollowsShellStatus`.
- [ ] **Step 2:** FAIL. **Step 3:** implémenter. **Step 4:** PASS. **Step 5:** Commit.

### Task 7: Écran Machine et compte, routage des états finaux

**Files:**
- Create: `android/app/src/main/kotlin/app/fondation/android/ui/machine/{MachineScreen.kt, MachineViewModel.kt}`
- Create: `android/app/src/main/kotlin/app/fondation/android/ui/AppNavigator.kt`
- Modify: `MainActivity.kt`
- Test: `android/app/src/test/kotlin/app/fondation/android/ui/{machine/MachineViewModelTest.kt, AppNavigatorTest.kt}`

**Interfaces:**
- Produces: `MachineViewModel` : `state(machineName: String?, connection: ConnectionState, signedIn: Boolean)`, `signOut()` qui appelle `accountSignOut()` puis navigue vers `Routes.PAIRING`.
- Produces: `fun startRoute(hasEndpoint: Boolean): String` et `fun routeFor(state: ConnectionState): String?` dans `AppNavigator.kt`. `REVOKED`, `SIGN_IN_REQUIRED`, `ACCOUNT_ROOT_CHANGED`, `INCOMPATIBLE` renvoient `Routes.PAIRING` ; les autres `null` (rester). Message affiché sur l'appairage : un texte par état.
- Démarrage : `startRoute(hasEndpoint)` ; si endpoint, `repo.ensureStarted()` et accueil avec le shell du cache.

- [ ] **Step 1:** Tests : `terminalStatesRouteToPairing`, `onlineAndOfflineStay`, `noEndpointStartsOnPairing`, `signOutCallsCoreAndRoutes`.
- [ ] **Step 2:** FAIL. **Step 3:** implémenter. **Step 4:** PASS. **Step 5:** Commit.

### Task 8: Service de compte, jetons FCM et expéditeur FCM HTTP v1

**Files:**
- Create: `services/account/internal/store/migrations/00NN_push_platform.sql` (numéro suivant)
- Create: `services/account/internal/fcm/{fcm.go, fcm_test.go}`
- Modify: `services/account/internal/app/push.go`, `services/account/internal/app/connect.go` (route `POST /v1/devices/push-token`), `services/account/internal/config/config.go`
- Modify: `services/account/infra/main.bicep` (secret `fcm-service-account`, variable `FCM_SERVICE_ACCOUNT_JSON`)
- Test: tests existants de la route push-token et de `sendAll`, plus nouveaux cas

**Interfaces:**
- Produces: colonne `devices.push_platform text not null default 'apns'`.
- Route `POST /v1/devices/push-token` : accepte `platform` (`apns`, `fcm`, `wns` ; absent = `apns`). Validation : `apns` garde la regex hex actuelle ; `fcm` accepte `^[A-Za-z0-9_:\-]{100,4096}$`, sans passage en minuscules ; `wns` refusé en `400 unsupported_platform` pour l'instant.
- Produces: `fcm.New(serviceAccountJSON string) (*Client, error)`, `(*Client) Send(ctx, Message) (Result, error)` avec `type Message struct { Token, Title, Body string; Data map[string]string; HighPriority bool }` et `Result{ Status int; Reason string }` avec `OK()` et `Gone()` (`404` ou erreur `UNREGISTERED`). Jeton OAuth2 tiré du compte de service (JWT RS256, portée `https://www.googleapis.com/auth/firebase.messaging`), mis en cache jusqu'à 1 min avant expiration. Champs exportés `TokenURL`, `SendURL`, `HTTP`, `Now` pour les tests.
- `pushTarget` gagne `platform string` ; `sendAll` envoie par APNs ou FCM selon la plateforme. Les push Live Activity restent APNs seulement. `Data` FCM porte `thread_id` et `kind`.
- `PushEnabled()` devient vrai si APNs ou FCM est configuré ; chaque expéditeur absent saute ses cibles.

- [ ] **Step 1:** Tests Go : `TestPushTokenAcceptsFCMToken`, `TestPushTokenKeepsAPNsDefault`, `TestPushTokenRejectsWNS`, `TestFCMSendBuildsV1Request` (faux serveur : chemin `/v1/projects/<project>/messages:send`, en-tête Bearer, corps `message.token`, `message.data.thread_id`), `TestFCMTokenCachedUntilExpiry`, `TestFCMUnregisteredIsGone`, `TestSendAllRoutesByPlatform`, `TestGoneFCMTokenIsCleared`.
- [ ] **Step 2:** `cd services/account && go test ./...` : FAIL. **Step 3:** implémenter. **Step 4:** PASS (y compris les tests existants).
- [ ] **Step 5:** Commit. Le déploiement du service et le secret Key Vault attendent les fichiers Firebase de Quentin : noter dans le ledger, ne pas déployer.

### Task 9: Push dans l'app

**Files:**
- Create: `android/app/src/main/kotlin/app/fondation/android/push/{FondationMessagingService.kt, PushRegistrar.kt}`
- Modify: `android/app/build.gradle.kts` (plugin `com.google.gms.google-services` appliqué seulement si `app/google-services.json` existe ; `BuildConfig.PUSH_ENABLED`), `AndroidManifest.xml`, `MainActivity.kt` (extra `threadId`)
- Modify: `android/.gitignore` (`app/google-services.json`)
- Test: `android/app/src/test/kotlin/app/fondation/android/push/PushRegistrarTest.kt`

**Interfaces:**
- Produces: `class PushRegistrar(repo: FondationRepository, tokenSource: suspend () -> String?)` : `onConnected()` et `onNewToken(token)` appellent `registerPushToken(PushPlatform.FCM, token, false)` une fois par couple (jeton, machine) ; si `PUSH_ENABLED` est faux, ne fait rien.
- `FondationMessagingService.onMessageReceived` : notification avec le titre et le texte reçus ; le `PendingIntent` ouvre `MainActivity` avec `threadId`, qui navigue vers `Routes.thread(threadId)`. Canal `approvals` (importance haute) et `activity`.
- Demander `POST_NOTIFICATIONS` au premier appairage réussi.

- [ ] **Step 1:** Tests : `registersOnConnect`, `registersNewToken`, `doesNotReRegisterSameToken`, `disabledDoesNothing`.
- [ ] **Step 2:** FAIL. **Step 3:** implémenter. **Step 4:** PASS, et `./gradlew :app:assembleDebug` passe sans `google-services.json`.
- [ ] **Step 5:** Commit.

### Task 10: Bout en bout sur fondev-linux et job CI `android-app`

**Files:**
- Create: `scripts/android/emulator.sh` (`start` / `stop`, version complète de celle de Task 2), `scripts/android/e2e.sh`
- Create: `android/app/src/androidTest/kotlin/app/fondation/android/e2e/FullTurnTest.kt`
- Modify: `.github/workflows/ci.yml` (job `android-app`)

**Interfaces:**
- `e2e.sh` : construit et lance un `fondationd` de test sur la VM (même méthode que `crates/fondation-client-core/tests/support/mod.rs`, `TestDaemon`), obtient un lien d'appairage par `/api/pair/scoped`, réécrit l'hôte en `10.0.2.2`, démarre l'émulateur, installe l'app, lance `FullTurnTest` avec l'argument d'instrumentation `pairLink`, approuve la demande d'appairage par `/api/pair/requests/{id}/approve`.
- `FullTurnTest` : appairage par lien, accueil, envoi de « Réponds juste OK », texte en direct visible, réponse finale affichée. Une seconde méthode `connectSignInListsMachines` s'exécute seulement si `FONDATION_E2E_ACCOUNT_URL` et la clé mail sont présents (lus depuis `~/.config/fondev/e2e.env` par le script, jamais affichés).
- Job CI `android-app` (ubuntu-24.04) : `build-android.sh`, `./gradlew :app:testDebugUnitTest :app:assembleDebug --no-daemon`. Pas d'émulateur en CI.

- [ ] **Step 1:** Écrire `FullTurnTest`.
- [ ] **Step 2:** `scripts/android/e2e.sh` sur fondev-linux : PASS (vérifier d'abord `/dev/kvm` ; sinon suivre le risque du spec et le noter).
- [ ] **Step 3:** Ajouter le job CI, pousser, vérifier vert.
- [ ] **Step 4:** Commit.
