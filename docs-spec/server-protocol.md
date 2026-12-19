# Spécification Serveur, Protocole & Remote (`fondationd`)

Basé sur l'analyse directe de `pingdotgg/t3code` (`apps/server`, `packages/contracts`, `packages/client-runtime`, `docs/internals/01–09`, `16`).
Objectif : spécifier l'intégralité du comportement serveur de T3 Code et son équivalent cible en Rust (`fondationd`), dans le respect des budgets de performance (`< 15 Mo` RAM au repos, `< 60 Mo` pour 10 threads actifs, `~0 %` CPU au repos, démarrage `< 150 ms`).

---

## 1. Frontières de responsabilité (Ownership)

Principe fondamental hérité de T3 Code : **l'exécution reste toujours sur l'environnement qui possède le workspace**. Un client distant (desktop, web, mobile) ne substitue jamais son système de fichiers, ses identifiants d'agents ou son état local à ceux de l'environnement.

| Couche | T3 Code actuel | Cible Rust (`Fondation Ultra`) |
| --- | --- | --- |
| **Serveur / Environnement** | `apps/server` (Node 26, Effect, SQLite) | `fondationd` — binaire unique Rust (`tokio`, `axum`, `rusqlite`) |
| **Contrats filaires** | `packages/contracts` (Effect Schema, JSON sur WS) | `fondation-protocol` (types Rust + encodage binaire `postcard` / `rkyv`, fallback JSON/SSE pour compatibilité ou debug) |
| **Runtime client partagé** | `packages/client-runtime` (TypeScript, reconnect/sync) | `fondation-client-core` (crate Rust exportée via UniFFI vers Swift/Kotlin et WASM vers Web) |
| **Stockage durable** | `~/.t3/userdata/statev2.sqlite` + `settings.json` | `~/.fondation/userdata/state.sqlite` (WAL, index stricts, aucun scan linéaire au démarrage) |

### Propriété des réglages (`Settings ownership`)
- **Préférences client** (thème, raccourcis locaux, disposition UI) : stockées sur le client.
- **Défauts d'environnement & overrides projet** : stockés sur le serveur propriétaire.
- Un réglage destiné à un environnement indisponible ne bascule **jamais** silencieusement vers un autre environnement.
- L'édition « Tous les environnements » est une écriture en lot explicite sur les serveurs actuellement connectés, jamais une promesse de synchro globale implicite.

---

## 2. Moteur d'orchestration événementielle (Event-Sourced)

T3 Code utilise `orchestration-v2`, dont le modèle est sain et intégralement conservé dans `fondationd` :

```mermaid
flowchart LR
    CMD["Command (RPC / Worker)"] --> ORCH["Orchestrator (Pur, sans I/O)"]
    ORCH --> SINK["EventSink (1 transaction SQLite)"]
    SINK --> EV["Event Log (fenêtre bornée)"]
    SINK --> PROJ["Projections (source de vérité)"]
    SINK --> REC["Command Receipts (idempotence)"]
    SINK --> OUT["Outbox Effects"]
    SINK --> PUB["Notify Subscribers (WS Deltas)"]
    OUT --> WORK["EffectWorker (async I/O)"]
    WORK --> CMD
```

### Invariants critiques
1. **Zéro I/O dans la décision ni dans la transaction SQLite.** `Orchestrator` valide la commande sur l'état courant et émet des événements + effets outbox.
2. **Accusé de réception = intention commitée**, jamais exécution terminée. Les effets (lancement de tour provider, capture de checkpoint, sync PR, notifications) tournent après commit via `EffectWorker` et renvoient leurs résultats sous forme de nouvelles commandes.
3. **Reprise après crash :** au redémarrage, les effets liés à un process provider mort sont retirés (jamais rejoués à l'aveugle) ; les curseurs d'événements et la sélection de récupération utilisent des index SQLite (zéro scan complet de l'historique).
4. **Fenêtre d'événements bornée :** les projections persistées sont la source de vérité ; le journal d'événements sert au replay court et à l'audit. Les événements conservés doivent rester décodables à travers les montées de version.
5. **Séparation fin de tour / finalisation :**
   - Un run passe `completed` dès que le tour du provider se termine (la durée mesurée s'arrête là).
   - La capture du checkpoint de fin de tour et la mise à jour diff/PR tournent ensuite dans l'outbox sur la lane du thread. Tant que le checkpoint est en attente, steers, tours en file, rollbacks et restaurations s'alignent derrière lui.
6. **Settlement serveur :** l'état « settled » (résolu/archivable) d'un thread appartient au serveur, jamais déduit des horloges locales ni d'un cache PR client.

### Objets du domaine & types d'items de timeline
- **Entités :** `Environment`, `Project` (mono-repo ou multi-dossiers / task folders), `Worktree`, `Thread` (avec parenté / forks / sous-agents / `linkOrigin`), `Run`, `RunAttempt`, `ProviderSession`, `ProviderThread`, `ProviderTurn`, `ExecutionNode`, `Checkpoint`, `PlanArtifact`, `RuntimeRequest`, `ContextHandoff`, `ScheduledTask`, `WorkflowRun`.
- **Types de nœuds (`TurnItem`) :**
  `user_message`, `assistant_message`, `reasoning`, `proposed_plan`, `todo_list`, `command_execution`, `file_change`, `file_search`, `web_search`, `approval_request`, `user_input_request`, `secret_request`, `link_request`, `handoff_request`, `feedback_request`, `checkpoint`, `subagent`, `dynamic_tool`, `compaction`, `handoff`, `fork`, `thread_created`, `run_interrupt_request`, `run_interrupt_result`, `system_notice`, `notification`, `error`.

---

## 3. Protocole filaire & API RPC (Catalogue complet)

Dans T3 Code, les clients parlent au serveur via WebSocket (RPC bidirectionnel + streams d'abonnements) et HTTP (auth, assets signés, upload de pièces jointes, tunnel de preview, OAuth MCP).

### Domaines RPC à couvrir
| Domaine | Méthodes clés (T3 Code `WS_METHODS` + `ORCHESTRATION_V2`) |
| --- | --- |
| **Orchestration** | `dispatchCommand`, `launchThread`, `forceStopThread`, `stopWorkflow`, `getThreadProjection`, `getThreadFamily`, `getThreadTitles`, `getThreadLinkMetadata`, `getWorktreeThreadIds`, `getArchivedShellSnapshot`, `getOlderSettledThreads`, `getTurnItem`, `getTurnDiff`, `getFullThreadDiff`, `getNativeChildWork`, `getWorkflowScript`, `searchThreads`, `searchThread`, `searchThreadStream` |
| **Subscriptions live** | `subscribeShell` (navigation incrémentale), `subscribeThread` (timeline d'un thread + curseur), `subscribeCommandOutput` (sortie brute uniquement si ligne dépliée), `subscribePromptSuggestion` (prédictions de prompt), `subscribeVcsStatus`, `subscribeProjectClones` |
| **Projets & Fichiers** | `projects.{listEntries, listIgnoredFiles, readFile, writeFile, searchContents, searchEntries, mutate, ensureScratch, createNew, createFromThread}`, `threads.moveWorkspace`, `filesystem.{browse, getMetadata}`, `workspace.{listFolders, scanFolders, taskFolder, addTaskFolderRepository, layoutCommands, approveLayoutCommands}`, `shell.openInEditor`, `projectClone.{start, cancel, retry}` |
| **Assets & Pièces jointes** | `assets.{createUrl, persistChatAttachments}`, `attachments.{createUploadUrl, delete}` (URLs signées liées à `device/inode`, jamais copiées dans le workspace) |
| **VCS, Git & Review** | `vcs.{init, pull, refreshStatus, listRefs, createRef, switchRef, createWorktree, removeWorktree}`, `git.{runStackedAction, resolvePullRequest, preparePullRequestThread}`, `review.{getBranchCommits, getDiffPreview, getDiffFileContents}` |
| **Pull Requests & Forges** | `pullRequests.{list, listStats, filterOptions, summary, routing, routingIdentity, stack, linkedThreads, detail, preview, checks, activity, reviewGuide, generateReviewGuide, threadComments, diffFileContents, filesViewed, setFilesViewed, changeBreakdown, runAction, update, comment, updateComment, submitReview, replyToThread, setThreadResolution, setReaction, invalidate, reportState, subscribeRefreshes, reviewerCandidates, requestReviewers, labelCandidates, setLabels}`, `sourceControl.{lookupRepository, cloneRepository, publishRepository, signIn*, appAccess, starred, star}` |
| **Issues** | `issues.{list, detail, comments, templates, candidates, create, comment, update, setState, react, linkedThreads}`, `issueTrackers.{list, connect, bindProject}` |
| **Terminaux** | `terminal.{open, attach, observe, write, resize, clear, close}` |
| **Preview Web** | `preview.{open, resize, adjust, close, list, clearProfile, reportProfiles, reportStatus, stopLocalServer}` |
| **Devices (Sim/Emu)** | `device.{configure, list, testHost, easAccount, simlockIdentity, open, close, shutdown, detail, action}` |
| **Providers, Auth & MCP** | `provider.auth.{start, complete, respond, cancel, removeMethod, logout, subscribe}`, `provider.install.{start, cancel, subscribe, remove}`, `provider.mcpSignIn.{start, complete}`, `mcpGateway.{servers, serverIcons, signInStart, signInComplete, signOut}`, `mcpApps.{callTool, toolInfo, readResource, updateModelContext}`, `tools.{list, agentMcpServers}`, `agentSessions.{scan, import}`, `server.*AcpRegistry*` |
| **Workflows & Crons** | `workflows.{subscribe, counts, get, about, answer, resume, cancel, getDefinition, saveDefinition, deleteDefinition}`, `scheduledTasks.{subscribe, upsert, setEnabled, delete, runNow, rotateWebhookToken, listWebhookDeliveries, getWebhookDelivery}` |
| **Peer Links & Handoff** | `peerLinks.{list, names, link, unlink, answerRequest, subscribeThread, threadHistoryPage, threadItem, pairClient, pairLink}`, `threadHandoff.{options, start, cancel, adopt}` |
| **Partage, Secrets & Feedback** | `guestShare.create`, `secrets.answerRequest`, `agentFeedback.answerRequest`, `provider.uploadFeedback` |
| **Serveur, Santé & Quotas** | `server.{probe, getConfig, getSettings, updateSettings, refreshProviders, updateProvider, updateServer*, commitDesktopUpdate, upsertKeybinding, removeKeybinding, getDatabaseStorage, reclaimDatabaseSpace, runStorageCleanup, getTraceDiagnostics, getProcessDiagnostics, getHostResources, getProcessResourceHistory, getResourceTelemetryHistory, getUsageSummary, refreshUsageRates, prepareTriage, signalProcess, reportClientActivity}` |

### Règles strictes d'efficacité filaire (Wire Budgets)
Ces invariants de T3 Code (`16_performance-regressions.md`) deviennent des contraintes natives de `fondationd` :
- **Aucun snapshot complet après l'abonnement initial :** uniquement des deltas ordonnés par curseur de séquence.
- **Shell incrémental partiel :** `subscribeShell` n'envoie que les threads actifs de navigation (exclut archives, sous-agents inactifs et vieux threads settled). Une ligne absente ne signifie jamais que le thread est supprimé.
- **Fenêtres bornées + sauts avec « gaps » :** l'ouverture à froid et la pagination bornent octets et lignes avant décodage. Sauter loin dans l'historique renvoie la page cible avec un marqueur de `gap` (`detach`), sans charger tout l'intervalle.
- **Zéro corps brut d'outils dans les snapshots :** sorties brutes de commandes, résultats volumineux et corps complets de diffs sont omis du snapshot principal et chargés à la demande.
- **`CommandOutputHub` hors event-store :** le streaming de sortie terminal/commande est diffusé en mémoire uniquement aux clients ayant la carte dépliée, sans jamais passer par SQLite.
- **Encodage cible Rust :** trames binaires (`postcard` ou `rkyv`) compressées (`zstd` sur liens distants), avec négociation de capacités pour que serveurs et clients évoluent indépendamment.

---

## 4. Authentification, Sécurité & Permissions (Scopes)

### Modèle de sessions scopées
- **18 permissions granulaires** vérifiées à chaque RPC côté serveur (un handshake WS authentifié n'accorde aucun droit implicite) :
  - Orchestration : `orchestration:read`, `orchestration:operate`
  - Fichiers & Terminaux : `filesystem:read`, `filesystem:write`, `terminal:read`, `terminal:operate`
  - Git / Review : `source-control:write`, `review:write`
  - Réglages & Providers : `settings:write`, `providers:manage`, `environment:maintain`
  - Surfaces : `preview:operate`, `diagnostics:read`
  - Accès & Relais : `access:read`, `access:write`, `relay:read`, `relay:write`, `relay:configure`
- **Réduction uniquement (narrowing) :** un échange de lien d'appairage ne peut que restreindre les scopes, jamais les élargir.
- **Binding cryptographique DPoP (ES256 ou Ed25519) :** les tokens sont liés à la clé de preuve du client. Les WebSockets utilisent des tickets éphémères frappés par HTTP authentifié (aucun secret longue durée dans l'URL WS). Les sessions appairées directement se renouvellent sur place sans couper la socket ; les sessions relais/CLI/desktop ne s'auto-renouvellent pas.
- **Frontière système de fichiers :** `filesystem:read` suit les droits de l'utilisateur OS ; `filesystem:write` reste confiné à la racine du workspace (symlinks résolus). Les URLs d'assets signés vérifient `(device, inode)` à chaque lecture.
- **Principaux non standards :**
  - **Guest links :** jetons HMAC liés à un partage de thread unique, jamais dans `SessionStore` (impossible d'appeler RPC/WS/MCP).
  - **MCP clients externes (`/mcp`) :** OAuth PKCE stateless, plafonnés par un niveau lecture seule ou un mode runtime maximal.
  - **Commandes de layout (`t3.json` / `fondation.json`) & scripts projet :** exigent une approbation explicite du texte exact par un humain (`terminal:operate`), jamais par un agent ; ignorés en dessous de Full access.
  - **Push hooks Git en dessous de Full access :** désactivés (`-c core.hooksPath=/dev/null` + `hook.<name>.enabled=false`) sauf approbation humaine par digest exact des fichiers/commandes de hooks à chaque push.
- **Politique gérée (Admin / Enterprise `managedPolicy`) :** permet de plafonner `maxRuntimeMode`, restreindre les providers/relais ou bloquer certains scripts.

---

## 5. Accès distant, Relais & Multi-environnements

L'identité d'un environnement (`EnvironmentId`) est indépendante de sa route réseau.

| Mode de connexion | T3 Code actuel | Cible `Fondation Ultra` |
| --- | --- | --- |
| **Local / LAN** | HTTP/WS direct, appairage par QR code / lien | Idem + découverte mDNS/Bonjour optionnelle, QR Ed25519 |
| **Tailscale** | `packages/tailscale` expose l'endpoint, auth gérée par le serveur | Idem, zéro compte requis |
| **SSH** | `packages/ssh` lance ou détecte le serveur distant + tunnel | Tunnel SSH natif (`russh` ou CLI `ssh`), respect de la propriété du process |
| **Relais Cloud** | T3 Connect (Clerk + Cloudflare Workers + `cloudflared` post-quantique + DPoP bootstrap + Durable Object pour webhooks offline) | Relais léger sans compte obligatoire (clé Ed25519), chiffrement bout-en-bout (Noise / MLS) pour que le relais reste aveugle, notifications push APNs, inbox webhook optionnelle |
| **Transport mobile** | WebSocket + reconnexion `client-runtime` (probe + course de socket au réveil mobile) | WebSocket au MVP, puis **QUIC (`quinn`)** pour migration Wi-Fi/5G instantanée sans head-of-line blocking |

### Multi-machines : Peer Links & Handoff portable
- **Peer links :** un environnement se connecte au `/mcp` d'un autre environnement comme client OAuth. Les appels transférés ne peuvent que **rétrécir** les permissions (`Mode-Limit`). Les threads créés par un lien non-Full-Access portent un tampon immuable `linkOrigin` les empêchant de toucher aux réglages, projets ou autres threads.
- **Handoff portable :** transférer un thread (contexte + branche/diff) d'une machine à une autre (ex. Mac → VPS), avec suivi d'adoption.
- **Machines souvent hors ligne (`alwaysOn: false`) :** les laptops se déclarent comme tels pour éviter les faux états d'erreur dans les vues globales quand un autre environnement est disponible.

---

## 6. Sous-systèmes serveur clés

### 6.1 Terminaux intégrés
- **T3 Code :** `node-pty` + `libghostty-vt` (émulation VT) / flux terminal vers client.
- **Cible `fondationd` :** `portable-pty` + parser VT côté serveur (`vte` ou `alacritty_terminal` / `libghostty-vt`), envoi de **diffs de grille d'écran** (dirty rows/cells) au client au lieu du flux brut, avec modes `attach` (interactif) et `observe` (lecture seule).

### 6.2 Git, Worktrees, Checkpoints & Forges
- **Worktrees par thread :** création/nettoyage isolés, support des projets multi-dossiers (`t3.json` / `fondation.json`), copie/setup automatique approuvé.
- **Checkpoints :** refs Git cachées `refs/fondation/checkpoints/<thread>/<n>` (n'ajoutent aucun commit à la branche utilisateur). Le rollback vérifie **d'abord** que le provider sait rembobiner sa conversation avant de toucher au disque.
- **Forges supportées dans T3 Code :** GitHub, GitLab, Bitbucket, Azure DevOps, Forgejo, GitCafe, Cursor Origin, TanStack Source (stack de PR, checks CI, commentaires de review, guide de review généré par IA, état « files viewed »).
- **Issue trackers :** Linear, Jira, GitHub/GitLab Issues (liés aux threads).
- **Cible `fondationd` :** `gix` (gitoxide) pour les lectures ultra-rapides (status, diffs, refs, branches) + CLI `git` pour les opérations d'écriture complexes (worktree, push avec garde-fous hooks, rebase) au début.

### 6.3 Tâches planifiées, Workflows & Automations
- **Scheduled tasks :** tâches cron ou déclenchées par webhook (avec rotation de token, journal des livraisons, script « gate » approuvé par un humain).
- **Workflows :** pipelines déclaratifs multi-étapes/multi-agents avec état durable, pauses d'approbation/question humaine (`workflows.answer`), reprise (`workflows.resume`) et annulation.
- **Triage & Awareness :** détection de threads nécessitant une action humaine, regroupement et notifications (desktop + push mobile).

### 6.4 Secrets, Voix, Aperçus & Télémétrie
- **Gestion des secrets :** références vers gestionnaires externes (1Password Service Account / Connect, Keychain macOS) résolues à la volée côté serveur sans jamais renvoyer de valeur brute au client, + flux `request_secret` sécurisé (livraison par fichier pour `sudo -S`).
- **Voix & Synthèse :** `native/apple-speech` (dictée native macOS/iOS), transcription cloud optionnelle, lecture à voix haute (`readAloud`).
- **Preview Web & Loopback tunnel :** navigateur partagé automatisable par les agents (`preview_*`), avec proxy SOCKS5 fixe en desktop pour tunneler `localhost` distant sans jamais retomber sur le `localhost` local du client.
- **Devices (iOS Simulator / Android Emulator) :** flux écran + actions (`device_*`) sur la machine locale ou un hôte Mac SSH distant.
- **Rendu HTML & Visuels :** rendu sandboxé d'HTML/graphiques inline (`html_preview` / `html_render`).
- **Observabilité & Sonde native :** `native/resource-monitor` (déjà en Rust dans T3 Code !), traces OpenTelemetry asynchrones avec rotation, historique CPU/RAM par process et alertes de pression hôte dans la sidebar.

## 7. File d'attente des messages et questions à plusieurs volets

### 7.1 File d'attente (T3 `ThreadQueueControl`, `ThreadQueueSheet`)

Envoyer pendant un tour : commande `queue_turn` sur `POST /api/dispatch`
(`{ "type": "queue_turn", "thread_id", "run_id", "text", "attachments": [AssetRef], "sender"? }`).
La file part toute seule à la fin d'un tour réussi ; après un arrêt, un échec ou une limite d'usage
elle reste en pause (`is_held`) jusqu'à « Resume queue ». Routes (`crates/fondation-remote/src/turn_queue.rs`) :

| Méthode | Route | Corps | Effet |
|---|---|---|---|
| GET | `/api/threads/{thread_id}/queue` | | `{ queued: [QueuedTurn], send_now: "turn"\|"steer"\|"blocked", can_send_now, can_promote_to_steer, is_held }` |
| PATCH | `/api/threads/{thread_id}/queue/{run_id}` | `{ "text", "attachments"?: [hash_blake3] }` | édite (204) |
| DELETE | `/api/threads/{thread_id}/queue/{run_id}` | | retire (204) |
| POST | `/api/threads/{thread_id}/queue/{run_id}/move` | `{ "before_run_id": string\|null }` | réordonne (204) |
| POST | `/api/threads/{thread_id}/queue/{run_id}/send-now` | | nouveau tour si le fil est libre, sinon steer du tour en cours (204, 409 si `blocked`) |
| POST | `/api/threads/{thread_id}/queue/resume` | | relance une file en pause (204, 409 si la limite d'usage tient) |

FondationKit : `loadTurnQueue`, `editQueuedTurn`, `removeQueuedTurn`, `moveQueuedTurn`, `sendQueuedTurnNow`,
`resumeTurnQueue` (`FondationAPI+TurnQueue.swift`).

### 7.2 Questions à plusieurs volets (T3 `pendingUserInput.questions`, `multiSelect`)

L'item `user_input_request` garde `prompt` / `options` / `multi_select` pour une question simple et ajoute :

```json
{
  "questions": [
    { "id": "platforms", "header": "Plateformes", "question": "Markdown",
      "options": [{ "label": "iOS", "description": "?", "value": "?", "preview": "?" }],
      "multi_select": true, "min_selections": 2, "allow_custom_answer": true,
      "initial_answer": "?", "required": true }
  ],
  "answers": { "platforms": ["iOS", "macOS"], "channel": "App Store" },
  "dismissible": true
}
```

Champs facultatifs absents du JSON quand ils sont vides : un ancien client relit l'item sans changement.

- Répondre : `{ "type": "respond_user_input", "thread_id", "request_id", "answer": "", "answers": { id: string | [string] } }`.
  Le daemon vérifie comme T3 `buildPendingUserInputAnswers` (`fondation_protocol::validate_user_input_answers`) :
  question requise sans réponse, option inconnue, texte libre refusé (`allow_custom_answer: false`), plusieurs
  options pour un choix simple, moins de `min_selections` cases. Refus : HTTP 400 `invalid answer: ...`.
  L'agent lit un bloc par question (`question\nréponse`, « None selected » pour un choix multiple vide).
- Refuser : `{ "type": "dismiss_user_input", "thread_id", "request_id" }`, seulement si `dismissible` (sinon 400).
  La réponse enregistrée est `USER_INPUT_DISMISSED`.
- Droits : les deux commandes demandent le scope `orchestration.operate`.
- FondationKit : `respondUserInput(threadId:requestId:answers:) -> String?` et `dismissUserInput(threadId:requestId:) -> String?`
  (nil si accepté, sinon le message du daemon), modèles `UserInputQuestionDTO`, `UserInputOptionDTO`,
  `UserInputAnswerDTO`, règles `PendingUserInput` (`PendingUserInput.swift`).
- Replay : un tour qui contient `/question form` ouvre une demande à deux questions refusable.
