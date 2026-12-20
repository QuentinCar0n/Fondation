# Bots : interfaces partagées entre les plans P1 à P4

Ce fichier fixe les noms que les quatre plans (`2026-12-15-bots-p1.md` à `-p4.md`) utilisent en
commun. Spec : `docs/bots/SPEC.md`. P1 crée tout ce qui suit ; P2, P3 et P4 le consomment et
l'étendent sans le renommer. Un plan qui a besoin d'un nom absent d'ici le définit dans sa propre
section Interfaces.

## Crate `crates/fondation-bots`

Ajoutée aux `members` du workspace. Dépend de `fondation-store`, `fondation-protocol`,
`fondation-orchestrator`. Logs avec `tracing` (comme le reste du workspace), jamais de texte
saisi, de valeur de champ ni de capture dans un log.

| Fichier | Contenu public |
|---|---|
| `src/model.rs` | `Bot`, `BotEngine`, `NativeVendor`, `BotMode`, `BotWorkspace`, `BotPolicy`, `BotLimits`, `BotStatus` |
| `src/store.rs` | `BotStore` : accès aux tables `bots`, `bot_inbox`, `bot_journal` |
| `src/inbox.rs` | `InboxEntry`, `InboxSource`, `InboxState` |
| `src/policy.rs` | `ComputerCall`, `ComputerState`, `Decision`, `fn decide(...)` |
| `src/journal.rs` | `JournalEntry`, `JournalDecision`, `JournalOutcome` |
| `src/supervisor.rs` | `BotSupervisor`, trait `TurnEngine`, `TurnContext`, `TurnOutcome` |
| `src/engine_provider.rs` | `ProviderEngine: TurnEngine` (P1) |
| `src/engine_native/` | `NativeEngine: TurnEngine` (P2) |
| `src/computer/protocol.rs` | `HelperRequest`, `HelperResponse`, `HelperError` |
| `src/computer/client.rs` | trait `HelperClient`, `SocketHelperClient`, `ProcessHelperClient` (`FONDATION_COMPUTER_HELPER`) |
| `src/computer/tools.rs` | `fn computer_tool_specs() -> Vec<ToolSpec>` (schémas JSON des 12 outils, réutilisés par P2) |
| `src/computer/mcp.rs` | serveur MCP `fondation-computer` |
| `src/api.rs` | `pub fn bots_router(rt: BotsRuntime) -> axum::Router` |
| `src/channels/` | trait `Channel`, `TelegramChannel`, `IMessageChannel` (P3) |
| `src/team.rs` | outils `bot_list`, `bot_send`, garde des 10 échanges (P4) |

## Types

```rust
pub enum BotMode { Supervised, Auto, FullAccess }            // serde: snake_case
pub enum NativeVendor { Anthropic, Xai, Openai }
pub enum BotEngine {
    Provider { provider_instance_id: String, model: String },
    Native { vendor: NativeVendor, model: String, secret_id: String },
}                                                            // serde: tag = "kind", camelCase
pub enum BotWorkspace { Session, Vm { vm_id: String } }      // serde: tag = "kind"
pub struct BotPolicy {
    pub allowed_apps: Vec<String>,          // bundle IDs
    pub allowed_folders: Vec<String>,       // chemins absolus
    pub approval_timeout_secs: u64,         // défaut 1800
    pub auto_resume: bool,                  // défaut true, reprise après 120 s d'inactivité
}
pub struct BotLimits {
    pub max_turn_secs: u64,                 // défaut 1800
    pub max_actions_per_turn: u32,          // défaut 300
    pub max_cost_usd_per_day: f64,          // défaut 5.0 (moteur natif)
}
pub enum BotStatus { Idle, Working, WaitingApproval, Paused, Blocked, Stopped }
pub struct Bot {
    pub id: String, pub name: String, pub avatar: String, pub persona: String,
    pub engine: BotEngine, pub mode: BotMode, pub workspace: BotWorkspace,
    pub policy: BotPolicy, pub limits: BotLimits, pub home_thread_id: String,
    pub status: BotStatus, pub status_reason: Option<String>,
    pub created_at: i64, pub updated_at: i64,
}

pub enum InboxSource { App, Schedule, Bot, Imessage, Telegram }
pub enum InboxState { Pending, Running, Done, Failed, Interrupted }
pub struct InboxEntry {
    pub id: String, pub bot_id: String, pub source: InboxSource,
    pub source_ref: Option<String>, pub coalesce_key: Option<String>,
    pub body: String, pub state: InboxState,
    pub created_at: i64, pub started_at: Option<i64>, pub finished_at: Option<i64>,
}

pub struct ComputerCall { pub tool: String, pub args: serde_json::Value, pub target_app: Option<String>,
                          pub target_is_secure_field: bool }
pub struct ComputerState { pub stopped: bool, pub screen_locked: bool, pub user_active: bool,
                           pub session_grants: std::collections::HashSet<String> }
pub enum Decision { Execute, AskCard, Refuse(RefuseReason) }
pub enum RefuseReason { Stopped, ScreenLocked, UserTookControl, LimitReached(String) }
pub fn decide(bot: &Bot, call: &ComputerCall, state: &ComputerState) -> Decision;

pub enum JournalDecision { Auto, ApprovedOnce, ApprovedSession, Denied, Timeout, Blocked }
pub enum JournalOutcome { Ok, Error, ScreenLocked, UserTookControl, Stopped }

#[async_trait::async_trait]
pub trait TurnEngine: Send + Sync {
    async fn run_turn(&self, ctx: TurnContext) -> TurnOutcome;
}
pub struct TurnContext { pub bot: Bot, pub entry: InboxEntry, pub memory: String,
                         pub journal_summary: Vec<JournalEntry>, pub screen_locked: bool,
                         pub frontmost_app: Option<String>, pub cancel: tokio_util::sync::CancellationToken }
pub enum TurnOutcome { Done { report: String }, Failed { error: String }, Interrupted, LimitReached(String) }

#[async_trait::async_trait]
pub trait HelperClient: Send + Sync {
    async fn call(&self, req: HelperRequest) -> Result<HelperResponse, HelperError>;
}
```

## Protocole du helper

Socket Unix `~/Library/Application Support/Fondation/computer.sock`, JSON une ligne par message.
Jeton dans `~/Library/Application Support/Fondation/computer.token` (`0600`, écrit par le démon).

```json
{"id":"r1","token":"...","tool":"ax_press","args":{"app":"com.apple.TextEdit","elementId":"..."},"workspace":{"kind":"session"}}
{"id":"r1","ok":true,"result":{...},"screenshotJpegB64":"...","durationMs":42}
{"id":"r1","ok":false,"error":{"code":"screen_locked","message":"..."}}
```

Codes d'erreur : `permission_missing`, `helper_unavailable`, `screen_locked`,
`user_took_control`, `stopped`, `not_found`, `invalid_args`. Requêtes de contrôle hors outils :
`status`, `set_banner`, `set_stopped`, `never_capture`, `ack_user_events`. Le champ `workspace`
existe dès P1 (toujours `session`) ; P4 ajoute `vm`.

- `set_banner` : args
  `{"botId":"bot_...","botName":"...","state":"running|paused|hidden","resumable":false}`.
  `botId` (optionnel pour un ancien démon) est la clé des bandeaux côté helper ; `botName` est le
  texte affiché. `resumable` (absent chez un ancien démon : `false`) vaut `true` seulement pour une
  pause de prise de main (`user_took_control`) : le helper n'offre « Reprendre » et n'accepte
  `requestResume` que pour ces bandeaux, et efface `resumeRequested` quand il n'en reste aucun.
  Une pause choisie par l'utilisateur (app ou API) envoie `false` : le bandeau ne la lève pas.
- `ack_user_events` : sans args (`{}`). Le démon l'envoie quand une carte d'approbation reçoit une
  réponse (autoriser une fois, pour la session, ou refuser), avant tout autre appel du tour, et
  jamais après un délai dépassé ou un arrêt. Les clics et touches qui ont servi à répondre ne sont
  pas une prise de main : le helper efface sa marque de prise de main (`takeover`).

## Points d'extension

- Scheduler : `ScheduleOptions.destination` gagne `{"kind":"bot","botId":"..."}` (P1).
- `BotsRuntime` porte `Arc<BotStore>`, `Arc<dyn HelperClient>`, `Arc<BotSupervisor>` et une
  table `engines: HashMap<&'static str, Arc<dyn TurnEngine>>` (`"provider"` en P1, `"native"`
  en P2).
- Canaux (P3) : écrivent dans l'inbox par `BotStore::push_inbox(...)` et répondent via
  `Channel::send(conversation_ref, text)` appelé par le superviseur à la fin du tour quand
  `entry.source` est un canal.
- Swift : `FondationKit` gagne `FondationAPI+Bots.swift` et les modèles `Bot`, `BotInboxEntry`,
  `BotJournalEntry` (P1) ; l'app Mac `BotsSidebarSection.swift`, `BotPage.swift` ; iOS
  `MobileBots*.swift`.
- Helper : `apple/Tools/FondationComputerHelper` (paquet Swift, produit `FondationComputerHelper.app`).

## Ajouts relevés après l'écriture des plans (15 décembre 2026)

Chaque plan liste ses propres ajouts en fin de document. Points communs tranchés ici :

- `ToolSpec` : struct propre à `fondation-bots` (`computer/tools.rs`), champs `name`, `description`,
  `input_schema`, `is_action` (P1). `fondation_mcp::ToolSpec` n'a pas de schéma. P2 et P4 l'utilisent.
- `BotsRuntime` : champs de P1 `host`, `paths`, `mcp_token`, `approvals`, `screens` ; P3 ajoute
  `channels` ; P4 ajoute `team`. Le service des VM n'est pas un champ : `BotSupervisor::vms()`
  rend l'`Arc<VmService>` du superviseur (préparation des tours VM), que `bots_router` sert aussi
  sous `/api/bots/vms`.
- Vault : un seul trait `fondation_bots::secrets::SecretVault { get, put, delete }` dans
  `crates/fondation-bots/src/secrets.rs`, créé par la première phase livrée entre P2 et P3 et repris
  tel quel par l'autre (P2 : `VaultSecretSource`, P3 : `HubVault`, deux implémentations sur
  `device_connectors`).
- Marqueur d'un `SendTurn` émis par un moteur : clé d'idempotence préfixée `bot_turn_`. `intercept`
  (P1 Task 13) ne met pas ces messages dans l'inbox.
- Thread maison : projet caché `prj_bot_<id>` (racine `~/.fondation/bots/<id>/work`), `link_origin`
  `bot:<id>`. Reconnu par `fondation_orchestrator::is_bot_home_thread` sur le lien `bot:` seul : un
  fork (`fork`) ou un sous-agent (`delegate`) rangé dans `prj_bot_<id>` reste un thread ordinaire.
  Le thread maison :
  `auto_settle_eligibility` le refuse (« bot home thread »), `archive-settled` le saute et
  `POST /api/threads/archive` le refuse (`BOT_HOME_REFUSAL`). `decide` passe chaque commande par
  `fondation_orchestrator::guard_bot_home_thread`, pour tout appelant (`/api/dispatch`, MCP, CLI,
  routes du shell) :
  - `SettleThread` (`settled: true`), `ArchiveThread` (`archived: true`) : `BotHomeThread`
    (« A bot's home thread cannot be settled or archived. Delete the bot instead. ») ;
  - `DeleteThread` tant que le thread n'est pas archivé, `DeleteProject` d'un projet qui en garde
    un non archivé : `BotHomeThreadDelete` (« A bot's home thread cannot be deleted. Delete the
    bot instead. ») ;
  - `UpdateThread` vers un autre projet (« Move to project », `/api/shell/threads/{id}/move`),
    `WorktreeBound` (mode `directory` de `workspace-folder`, worktrees), `UpdateProject` avec un
    nouveau dossier pour un projet `prj_bot_` (mode `project-directory`) : `BotHomeThreadMove`
    (« A bot's home thread cannot be moved. ») ;
  - `ArchiveThread` (`archived: false`) d'un thread maison archivé (son bot a été supprimé) :
    `DeletedBotHomeThread` ;
  - pour tout thread, `UpdateThread` vers un projet `prj_bot_` (`is_bot_project`) :
    `MoveIntoBotProject` (« A thread cannot be moved into a bot's project. »).
  Hors `decide`, `turn-into-project` et `POST /api/threads/{id}/handoff` (« Continue on another
  machine ») rendent 409 avec ce même texte. Restent permis : renommer, épingler, snoozer,
  modèle, effort, mode (borné à chaque tour), fork, dé-settler, désarchiver (sauf un thread maison
  archivé).
- Projets de bot réservés : `decide` (tout client) passe d'abord par
  `guard_bot_project_reserved` et refuse `CreateProject` d'un id `prj_bot_`, `CreateThread` dans un
  projet `prj_bot_` ou avec un `link_origin` `bot:` (`BotProjectReserved`, « Bot projects are
  reserved for their bot. »). Seul `FondationRuntime::dispatch_bot_runtime` (qui appelle
  `decide_for_bot_runtime`) les crée : `bots_glue` l'utilise pour le projet et le thread maison.
  Fork, sous-agent et `CreateThread` dont le `parent_thread_id` est un thread non archivé du même projet (side chat, threads créés par le provider pendant un tour du bot) restent permis s'ils n'ont pas de lien `bot:`. MCP
  `fondation_thread_launch` sans `project_id` ne choisit jamais un projet de bot. Un déplacement refusé
  par les règles des bots (`BotHomeThreadMove`, `MoveIntoBotProject`) rend 409 sur
  `/api/shell/threads/{id}/move`, comme turn-into-project et le handoff ; `/api/dispatch` garde
  400 pour toute erreur de l'orchestrateur.
- Suppression du bot : `delete_bot` annule d'abord son tour, puis envoie `ArchiveBotHomeThread`,
  commande interne (`#[serde(skip_deserializing)]` : aucun client ne peut l'envoyer). Son bras
  appelle `archive_thread` avec `force` : le thread maison et tous les autres threads de
  `prj_bot_<id>` sont archivés sans le contrôle « thread working » (un tour annulé peut encore
  finir). `DeleteProject` du projet passe ensuite. Au démarrage,
  `thread_bulk::unsettle_bot_home_threads` (appelé par `bots_glue::install_with`) dé-settle les
  threads maison rangés avant cette garde.
- `GET /api/bots/{id}/memory` rend `ETag` (sha256 hex entre guillemets) ; `PUT` accepte
  `If-Match` et rend 409 `{"error":"MEMORY.md changed since you opened it"}` sans rien écrire si
  le contenu a changé. Sans `If-Match`, le `PUT` reste sans condition.
- Textes d'interface en anglais, comme le reste des apps ; le spec garde ses libellés français
  comme référence de sens.
- API du démon (Task 20) : `GET /api/bots/state` rend `{"stopped": bool, "screenHolder":
  "<botId>"|null}` (source du stop global pour les clients ; un 404 d'un ancien démon retombe
  sur la clé KV). `DELETE /api/bots/{id}` publie l'événement `bot.deleted`
  (`{"type":"bot.deleted","bot_id":"..."}`, séquence 0), comme `bot.updated`, `bot.journal`,
  `bots.stopped` et `bots.screen`. `PUT` et `DELETE /api/kv/<clé>` rendent 403 pour les clés que
  le superviseur possède, listées dans `fondation_bots::store::SUPERVISOR_KV_KEYS` (aujourd'hui
  `bots.stopped` seule). `bots.never_capture`, `bots.stop_hotkey` et
  `bots.journal_retention_days` restent écrites par l'app Mac via `/api/kv` (Task 21/22).
- Protocole du helper : P1 ajoute la requête `inspect` et le champ `thumbJpegB64` ; P3 ajoute
  `imessage_poll`, `imessage_send` (jamais exposés au MCP) ; P4 ajoute les requêtes `vm_*` et le
  protocole invité vsock (port 7100).
- VM (P4, `crates/fondation-bots/src/vm.rs`) : `VmState`, `VmInfo` (le `VMStatus` du helper,
  camelCase, plus `boundBotId` rempli par le démon ; `input_monitoring: Option<bool>`, clé
  `inputMonitoring`, `#[serde(default, skip_serializing_if = "Option::is_none")]`, absente chez un
  invité ancien), `VmSpec`, `VmPatch`, `ImageSource` (`{"kind":"latest"}` ou
  `{"kind":"file","path":...}`), `VmHost`, `VmError { Helper, InUse, Code }` (`code()`,
  `http_status()`, `message()`), `request_workspace`, `check_workspace_assignment`, `VmService`
  (`host`, `list`, `get`, `create`, `update`, `install`, `start`, `stop`, `delete`, `show`,
  `ensure_running`), `vm_router`, `GUEST_READY_TIMEOUT_SECS` (180), `GUEST_PERMISSION_TEXT`
  (« The guest helper in the VM lacks Accessibility, Screen Recording or Input Monitoring. »).
  `ensure_running` refuse `guest_unavailable` avec ce texte quand `guestReady` est faux ou qu'une
  des trois permissions vaut `false`, et `guest_outdated` tout de suite quand l'invité est refusé
  pour sa version de protocole (`guestOutdated` vrai, `guestConnected` faux).
  - Routes : `GET /api/bots/vms/host` ; `GET`, `POST /api/bots/vms` ; `GET`, `PATCH`, `DELETE`
    `/api/bots/vms/{vm_id}` (`DELETE` : 204) ; `POST /api/bots/vms/{vm_id}/install` (corps
    `ImageSource`), `start`, `stop` (rendent le `VmInfo`), `show` (204). Erreurs au format des
    bots `{"error": "<texte>", "code": "<code>"}` : `vm_not_found` 404, `bad_request` 400,
    `helper_unavailable` 503, `internal` 500, et en 409 `vm_in_use`, `vm_not_ready`,
    `vm_not_running`, `vm_busy`, `vm_limit`, `vm_failed`, `guest_unavailable`, `guest_outdated`,
    `unsupported_host` (tous dans `docs/bots/error-codes.json`). Côté remote,
    `POST`, `PATCH` et `DELETE` sous `/api/bots/vms` demandent le jeton local
    (`needs_local_token`) ; les `GET` non.
  - `PATCH /api/bots/{id}` accepte `{"kind":"vm","vmId":...}` ; une VM déjà espace de travail
    d'un autre bot donne 409 `vm_in_use`.
  - `HelperError::Vm { code, message }` : `from_body` garde `vm_not_found`, `vm_not_running`,
    `vm_busy`, `vm_limit`, `vm_not_ready`, `guest_unavailable`, `guest_outdated`,
    `unsupported_host` (`VM_ERROR_CODES`) ; le code générique `error` du helper devient
    `vm_failed` pour une requête `vm_*` seulement (`from_body_for`, `is_vm_request`), ailleurs il
    reste `protocol_error`. Les requêtes `vm_*` gardent le délai de 60 s ; une requête longue d'un
    tour VM attend `VM_TOOL_TIMEOUT_SECS` (130 s), au-delà des 120 s du lien invité.
  - Invité muet dans un tour VM : si le `status` de l'hôte répond encore, l'appel rend
    `vm_unavailable: guest_unavailable: ...` sans échec du helper (ni resync de l'hôte, ni
    relance, ni blocage après trois). Seul un hôte muet compte comme échec du helper.
  - Statut de VM inconnu (lecture échouée ou jamais faite) : l'écran de la VM compte comme
    verrouillé. Un invité qui ne rapporte pas `inputMonitoring` lève un blocage Input Monitoring
    de son bot (l'hôte garde la règle P1 : absent ne lève jamais).
  - Tour d'un bot VM : `ActiveTurn.workspace` (espace du bot au début du tour) part dans chaque
    requête du tour (`inspect`, outils, `status`, `set_banner`, `reset_banners`) ; `set_stopped`,
    `never_capture` et `ack_user_events` restent sur l'hôte. Le statut d'une VM ne vaut que pour
    son bot (pause de prise de main, reprise après inactivité, `bootId` propre, levée d'un blocage
    de permission) ; la prise de main sur l'hôte ne met pas un bot VM en pause, et un bot VM ne
    prend pas le bail d'écran de la session.
