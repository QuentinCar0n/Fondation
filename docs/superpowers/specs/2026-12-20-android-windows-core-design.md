# Fondation Android et Windows : cœur client commun et infra de dev

Date : 2026-12-20. Statut : design validé en conversation, spec à relire.

## 1. Objectif

Fondation devient multiplateforme. On ajoute une app Android (Kotlin) et une app Windows complète, dont le démon `fondationd` porté en natif Windows. Toute la logique client vit dans un cœur commun en Rust, partagé par Android, Windows et, plus tard, les apps Apple. Tout le développement se fait sur des VM Azure : rien n'est construit ni modifié sur le Mac.

### Décisions prises

| Sujet | Décision |
|---|---|
| Périmètre Windows | App complète, `fondationd` porté en natif Windows (pas de WSL2) |
| Périmètre Android | Parité complète avec l'app iPhone dès la v1 publique |
| Partage de code | Cœur client Rust (`fondation-client-core`), exposé par uniffi |
| UI | Native sur chaque plateforme : Compose sur Android, WinUI 3 en C# sur Windows |
| Design | Natif + marque : Material 3 Expressive sur Android, Fluent 2 et Mica sur Windows, même navigation que sur Apple, accents indigo Fondation |
| Apple | Migration vers le cœur commun plus tard, par morceaux, sans bloquer la sortie Apple |
| Infra de dev | Deux VM Azure (Linux et Windows), accès par Tailscale, agents pilotés par T3 |

### Critères de réussite

- Le cœur client passe ses tests contre un vrai `fondationd` et contre le service de compte en mode test.
- Les bindings Kotlin et C# appellent le cœur (fonction async et callback d'observation) dans un test de fumée par langage.
- Aucun build, aucune modification du dépôt sur le Mac pendant tout le projet.

## 2. Découpage en sous-projets

Chaque sous-projet a son propre plan d'implémentation. Ce spec détaille les sous-projets 0 et 1. Les sous-projets 2 à 4 sont une feuille de route ; chacun aura son spec avant d'être planifié.

| # | Sous-projet | Machine | Dépend de |
|---|---|---|---|
| 0 | Infra de dev Azure | Azure | rien |
| 1 | `crates/fondation-client-core` | VM Linux, puis VM Windows pour le test C# | 0 |
| 2 | App Android | VM Linux | 1 |
| 3 | Portage Windows de `fondationd` | VM Windows | 0 |
| 4 | App Windows | VM Windows | 1, 3 |

Ordre : 0, puis 1. Ensuite 2 et 3 en parallèle (3 peut commencer dès 0). Le 4 vient en dernier.

## 3. Sous-projet 0 : VM de dev Azure

### 3.1 Ressources

Groupe de ressources dédié `fondation-dev`, région westus3. Rien d'autre de l'abonnement n'est touché. Tout est décrit en Bicep dans `infra/dev-vms/main.bicep`, sur le modèle de `services/account/infra/main.bicep`.

| VM | Image | Taille | Disque | Rôle |
|---|---|---|---|---|
| `fondev-linux` | Ubuntu 24.04 LTS | Standard_D8s_v4 (8 vCPU, 32 Gio) | 256 Gio SSD premium | Cœur Rust, Android SDK et NDK, cargo-ndk, émulateur Android sous KVM, tests du cœur contre `fondationd` |
| `fondev-win` | Windows 11 Pro | Standard_D8s_v4 | 256 Gio SSD premium | Rust `x86_64-pc-windows-msvc`, VS Build Tools, Windows App SDK, .NET 9, portage du démon, tests UI WinUI |

La série Dsv4 accepte la virtualisation imbriquée, ce que l'émulateur Android exige.

### 3.2 Réseau et accès

- NSG : tout trafic entrant public refusé. Aucune IP publique exposée en écoute.
- Accès par Tailscale sur les deux VM. SSH par clé uniquement (Linux et OpenSSH Server sur Windows). RDP par le tailnet seulement, pour regarder l'app Windows.
- Les agents travaillent sur les VM via T3 : T3 installé sur chaque VM, puis chaque VM liée avec `t3_environment_link`. Le travail est délégué à la VM concernée.

### 3.3 Code et secrets

- Le dépôt est cloné sur chaque VM. Le code passe par des branches GitHub : `feat/client-core`, `feat/android`, `feat/windows-daemon`, `feat/windows-app`. Le checkout du Mac n'est pas touché.
- Connexions GitHub, Claude et Tailscale sur chaque VM : faites par Quentin, par carte de saisie privée. Jamais dans le chat, jamais dans le dépôt, jamais dans un paramètre Bicep versionné.
- Les seules commandes lancées depuis le Mac sont les appels `az` qui créent et gèrent les VM, sans aucun build. Azure Cloud Shell est l'alternative si on veut que rien ne passe par le Mac.

### 3.4 Coût

- Arrêt automatique chaque jour à 02:00 PT (ressource `Microsoft.DevTestLab/schedules`), rallumage à la demande (`az vm start`).
- Ordre de grandeur actif : ~0,40 $/h pour Linux, ~0,75 $/h pour Windows (licence comprise). Disques : ~40 $/mois pour les deux.

### 3.5 Risque

Le quota Dsv4 en westus3 n'est pas vérifié. Première tâche du plan : vérifier le quota. Si westus3 refuse, basculer en centralus (accepte déjà la série B pour Postgres, voir `services/account/infra/README.md`).

### 3.6 Vérification

- `az vm list -g fondation-dev` montre les deux VM.
- Depuis le tailnet : SSH sur chaque VM, `kvm-ok` réussit sur Linux, `cargo --version` et `dotnet --version` répondent sur Windows.
- Chaque VM apparaît dans `t3_environment_links` et répond.

## 4. Sous-projet 1 : `crates/fondation-client-core`

### 4.1 Rôle

Toute la logique client, sans aucune UI. Les apps restent minces : vues et view models natifs qui observent le cœur. Le cœur dépend de `fondation-protocol` (serde, rmp-serde, zstd seulement), donc il réutilise les types du démon tels quels et compile pour Android et Windows.

### 4.2 Modules

| Module | Responsabilité | Équivalent Swift actuel |
|---|---|---|
| `transport` | HTTP (`reqwest` + rustls), WebSocket `/ws-json?stream_deltas=1` (`tokio-tungstenite`), reconnexion avec backoff, longue attente | `FondationAPI.swift`, `ReconnectBackoff.swift`, `LongPoll.swift` |
| `auth` | Lien `fondation://pair`, échange `POST /api/pair/exchange`, jetons clients `fct_`, lecture des scopes (`GET /api/connection/scopes`) | `PairedClientAuth.swift`, `FondationAPI+ClientPairing.swift` |
| `connect` | API de compte, Noise_IK avec `snow` (même implémentation que le démon), client du relais `/v1/relay/connect`, mux, chemin LAN direct | `AccountAPI.swift`, `AccountNoise.swift`, `AccountRelayTunnel.swift`, `RelayMux.swift` |
| `store` | État observable (machines, projets, fils, timeline, approbations, file des tours, notices), application des deltas de stream, cache SQLite (`rusqlite` bundled) dans un dossier fourni par l'app | `FondationAPI+StreamApply.swift`, `FondationAPI+ThreadPageCache.swift`, `FondationAPI+TurnQueue.swift` |
| `api` | Commandes typées, une par route utilisée par les apps | les `FondationAPI+*.swift` |

### 4.3 Surface FFI (uniffi)

- Objet `FondationClient`, créé avec un dossier de données et les callbacks de plateforme. Il possède son runtime tokio multi-thread.
- Commandes : méthodes async. Lectures d'état : getters synchrones qui renvoient des snapshots.
- Observation : callback `ClientObserver` qui reçoit des événements fins : `ThreadListChanged`, `TimelineDelta { thread_id, .. }`, `ApprovalRequested`, `ConnectionStateChanged`, `NoticePosted`. Côté app : `Flow` en Kotlin, `IObservable` en C#, `AsyncStream` en Swift.
- Callbacks fournies par chaque plateforme :
  - `SecureStore` : Android Keystore, Windows Credential Locker, plus tard Keychain.
  - `Logger` : vers logcat, ETW ou os_log.
- Jeton de push : l'app le passe par `register_push_token(platform, token)` (FCM sur Android, WNS sur Windows, APNs plus tard), plutôt que par un callback.
- Bindings générés, jamais modifiés à la main :
  - Kotlin : `uniffi-bindgen` officiel, dans `android/core-bindings`.
  - C# : `uniffi-bindgen-cs`, dans `windows/Fondation.Core`.
  - Swift : `uniffi-bindgen` officiel, plus tard, dans `apple/Packages/FondationCore`.

### 4.4 Erreurs

Un seul enum `ClientError` : `Network`, `Unauthorized`, `Revoked`, `ProtocolMismatch { got }`, `PartialCreate { thread_id, run_id, idempotency_key, detail }`, `ThreadClosed`, `RootChanged`, `InvalidState { detail }`, `Trust { detail }`, `Server { code, detail }` (le champ s'appelle `detail` car `message` heurte `Throwable.message` en Kotlin et `Exception.Message` en C#). uniffi le traduit en exception native dans chaque langage.

- `PartialCreate` : `create_thread` a créé le fil mais pas envoyé le premier message ; les valeurs de l'erreur permettent de réessayer sans doublon.
- `ThreadClosed` : `open_thread` : le fil a quitté le client pendant le chargement de sa page.
- `RootChanged` : le service de compte désigne une autre racine que celle épinglée ; rien n'est de confiance, l'app appelle `account_sign_out()` puis se reconnecte.
- `InvalidState` : l'appel ne correspond pas à l'état du client (pas attaché, aucun appairage en attente, `SecureStore` qui n'a pas gardé la valeur, racine épinglée d'un autre compte). Rien n'a été envoyé.
- `Trust` : chaîne de certificats ou racine de compte invalide, hors `RootChanged`. Réessayer ne sert à rien.
- `ProtocolMismatch` : renvoyée par les appels authentifiés tant que l'état est `Incompatible`.

`ConnectionState` : `Offline`, `Connecting`, `Online`, `Revoked`, `Incompatible`, `SignInRequired`, `AccountRootChanged`. Les quatre derniers sont finals : le flux ne se reconnecte pas, seul un nouvel `attach` ou `pair` en sort.

- Une réponse 401 `client_revoked` (jeton client LAN) efface le jeton, le pointeur vers l'environnement et le cache de cet environnement dans `SecureStore` et sur disque, et émet `ConnectionStateChanged(Revoked)`.
- Une version de protocole hors de la plage 1 à 2 passe l'état à `Incompatible` et ne tente pas de se reconnecter en boucle.
- Un tunnel Connect qui se termine tout seul : login du relais refusé de façon répétée, `SignInRequired` ; racine de compte changée, `AccountRootChanged` ; appareil à approuver sur la machine lors d'une reconnexion, `NoticePosted` (pas de boucle de reconnexion).
- `account_sign_out()` efface la session, la racine épinglée et le certificat, ferme le tunnel et supprime du cache les shells et pages des machines du compte.

### 4.5 Tests

- Tests Rust du cœur contre un `fondationd` lancé par le test (port libre, dossier de données temporaire), sur la VM Linux : appairage, liste des fils, envoi d'un tour, réception des deltas, approbation, révocation.
- Test de bout en bout Connect contre le service de compte en mode test (adresses `@fondation-test.invalid`, voir `services/account/infra/README.md`).
- Test de fumée Kotlin sur JVM (JNA) sur la VM Linux, et test de fumée C# sur la VM Windows : créer un client, appeler une commande async, recevoir un événement d'observation.
- CI : nouvelles cibles `aarch64-linux-android`, `x86_64-linux-android`, `x86_64-pc-windows-msvc` pour la crate.

### 4.6 Risque à lever en premier

Le support async de `uniffi-bindgen-cs` n'est pas vérifié. Première tâche du plan : un spike jetable qui expose une fonction async et un callback en C# sur la VM Windows. Si le spike échoue, le côté C# passe par des callbacks de complétion encapsulés en `Task`, sans changer le cœur.

### 4.7 Hors périmètre

Migration de FondationKit vers le cœur, UI Android et Windows, portage du démon, FCM dans le service de compte.

### 4.8 Deferred to later sub-projects

Hors du sous-projet 1, à reprendre plus tard :

- `GET /api/connection/scopes`.
- Chemin direct LAN avec repli sur le relais.
- Transport par long poll.
- File de tours et outbox dans le cœur.
- Notices au-delà de `extension_tripped`.
- Approbations d'extensions.
- Getter global de la boîte d'approbations.
- Identité de cache unifiée LAN et Connect.
- Dernière machine Connect persistée.
- Chiffrement au repos du cache SQLite sur Windows.
- Façade C# publique (sous-projet 4).
- Empaquetage AAR et `jniLibs` (sous-projet 2).
- `cargo test` sur la CI Windows.
- Métadonnées de vérification Gradle.

## 5. Feuille de route des sous-projets 2 à 4

Chacun aura son propre spec avant son plan.

### 5.1 Sous-projet 2 : app Android (`android/`)

- Kotlin, Jetpack Compose, Material 3 Expressive, accents indigo Fondation, même navigation que l'iPhone (landing façon Perplexity, avatar vers la liste complète, onglets).
- Parité complète avec l'iPhone, livrée en vagues. La v1 publique ne sort qu'une fois la parité atteinte.
- Équivalents Android : FCM pour le push (à ajouter dans `services/account`, à côté d'APNs), Health Connect pour la santé, Glance pour les widgets, notifications Live Updates (Android 16) pour les Live Activities, `SpeechRecognizer` sur l'appareil pour la dictée, MediaCodec pour le bureau à distance, ML Kit ou CameraX pour le scan QR.

### 5.2 Sous-projet 3 : portage Windows de `fondationd`

- Constat : aucun code `cfg(windows)` aujourd'hui, 47 fichiers `cfg(unix)` dans `crates/`.
- ConPTY (déjà pris en charge par `portable-pty`), named pipes à la place des sockets Unix (`computer.sock`, `desktop.sock`), service Windows à la place de launchd (`fondationd service install`), données dans `%LOCALAPPDATA%\Fondation`, ACL à la place des permissions 0600 (`api-token`, `client-tokens.json`, `cloud_noise.key`).
- Fonctions propres au Mac désactivées au départ : simulateurs, `FondationComputerHelper`, iMessage, bureau à distance.
- Release : artefact `x86_64-windows` signé dans `release.yml`, manifeste de mise à jour étendu.

### 5.3 Sous-projet 4 : app Windows (`windows/`)

- WinUI 3, Windows App SDK, C# .NET 9, Fluent 2 et Mica, accents indigo Fondation.
- Embarque `fondationd.exe` et le supervise comme `DaemonSupervisor` sur Mac. Icône dans la zone de notification.
- Packaging MSIX, signature avec Azure Trusted Signing, mises à jour signées.

## 6. Questions ouvertes

Aucune pour les sous-projets 0 et 1. Pour 2 à 4, à trancher dans leurs specs : niveau d'API Android minimum, version minimale de Windows, canal de mise à jour Windows (MSIX App Installer ou Velopack).
