# Spécification Providers, Agents & Orchestration MCP

Spécification des providers d'agents de Fondation, de leurs modes de permission et du serveur MCP injecté.

---

## 1. Principes d'architecture des Providers

1. **Frontière d'adapter stricte :** les protocoles, particularités de CLI, sessions et comptes restent confinés derrière le trait/interface `ProviderAdapter`. L'orchestrateur et les clients ne lisent **jamais** le nom d'un provider : ils lisent uniquement ses **capacités déclarées**.
2. **Routage par Instance (`ProviderInstanceId`), pas par Driver (`ProviderDriverKind`) :** un utilisateur peut configurer plusieurs comptes/profils sur le même driver (ex. Claude Pro perso + Claude Team pro, ou deux profils Codex) avec leurs propres variables d'environnement, secrets et sessions totalement isolés. Les credentials ambiants non configurés par l'instance sont nettoyés.
3. **IDs applicatifs primaires :** les IDs natifs des providers (`ProviderThreadId`, `ProviderTurnId`) sont toujours scopés par `(instance, session, thread)`. La fin d'un tour d'un sous-agent ne ferme jamais le run parent.
4. **Honnêteté des capacités et permissions :**
   - Ne jamais activer une capacité non supportée réellement (fork, rollback, steer, plan mode, subagents).
   - **Ne jamais émuler un mode de permission absent** en auto-approuvant les demandes côté serveur. Un mode stocké non supporté retombe sur **Supervised**.
   - Masquer le mode Plan si le provider ne produit pas de vraies cartes `proposed_plan`.
   - Rejeter le rollback d'un checkpoint **avant** de toucher aux fichiers si le provider ne peut pas rembobiner sa conversation.
5. **Health checks passifs :** la détection de disponibilité et de modèles en arrière-plan ne doit jamais ouvrir de session lourde (ni lancer de serveurs MCP, hooks ou écrans de login).
6. **Signaux de démarrage réels (`startupPhase`) :** pas de timers factices ; l'état de lancement reflète les notifications réelles du protocole jusqu'au premier token/événement.

---

## 2. Les 12 familles de capacités (`ProviderCapabilities`)

Chaque adapter expose une structure de capacités inspirée d'`OrchestrationV2ProviderCapabilities` :

| Famille | Capacités exposées |
| --- | --- |
| `sessions` | Persistance de session, reprise après arrêt, continuations sans prompt, phases de démarrage |
| `threads` | Création, reprise, fork natif vs handoff portable de contexte, import d'historique existant |
| `turns` | Envoi standard, `steer` en cours de tour, file d'attente, interruption propre (gated sur `turn_started`) |
| `streaming` | Deltas texte, deltas reasoning/thinking, streaming sortie commande hors event-store |
| `tools` | Appels d'outils natifs, outils dynamiques, serveurs MCP injectés, apps MCP interactives |
| `approvals` | Modes supportés (`supervised`, `auto_accept_edits`, `auto`, `full_access`), réponses avec feedback, questions structurées (`user_input_request`) |
| `planning` | Mode Plan natif produisant des cartes `proposed_plan` approuvables/éditables |
| `subagents` | Sous-agents natifs, routage des approbations enfants dans le thread parent, travail de fond survivant au tour |
| `context` | Compaction manuelle/automatique, pièces jointes (images, fichiers, extraits), workspaces multi-dossiers (`extraRoots`) |
| `checkpointing` | Support de rollback conversationnel synchronisé avec les checkpoints Git |
| `identity` | Lecture de quota/limites d'abonnement (`usage_limit` + `resetAt`), profils multiples, authentification OAuth/CLI |
| `runtimePolicy` | Niveau d'application (`provider-enforced` vs `client-boundary`), respect du plafond administrateur `maxRuntimeMode` |

---

## 3. Catalogue complet des Providers & Stratégie Rust

Fondation vise **10 drivers dédiés + tout agent ACP** (via le registre ACP ou commande locale) :

| Provider | Stratégie cible en Rust (`fondationd`) |
| --- | --- |
| **Claude Code** | **Natifs Rust (MVP) :** pilotage direct CLI `claude -p --input-format stream-json --output-format stream-json` + injection MCP + lecture usage/sessions locales |
| **Codex** | **Natifs Rust (Phase 2) :** client JSON-RPC stdio direct sur `codex app-server` (zéro Node) |
| **ACP générique & ACP Registry** | **Natifs Rust (Phase 2) :** un seul client ACP Rust strict (zéro workaround vendeur), installation/gestion d'agents du registre |
| **OpenCode** | **Natifs Rust (Phase 3) :** client HTTP/SSE `reqwest` direct |
| **Antigravity** | **Natifs Rust (Phase 3) :** profil ACP dédié sur le moteur ACP Rust |
| **Cursor** | **Sidecar Node optionnel** (lancé à la demande uniquement si l'utilisateur active Cursor) ou ACP si exposé |
| **Grok Build** | Client CLI/ACP Rust ou sidecar optionnel |
| **Kiro** | Client CLI/ACP Rust |
| **Pi** | Client CLI/ACP Rust |
| **Muse Code** | Client CLI/ACP Rust |
| **fx** | Client CLI/ACP Rust |
| **Replay / Evalbot (dev)** | **Indispensable en Rust dès le MVP** pour les tests de non-régression, benchmarks CI et tests UI déterministes |

### Catalogue de modèles (`model-manifest.json`)
- Embarqué dans le binaire `fondationd` pour un démarrage 100 % hors ligne, mis à jour en arrière-plan depuis une source distante selon `updatedAt`.
- Porte aussi la politique de versions minimales cassées (plutôt que des constantes codées en dur par driver).
- Sentinelle `"Default"` : jamais envoyée brute au provider (réinitialise la sélection de modèle de la session).
- Publicité paresseuse (*lazy config advertisement*) : attendre que la session annonce ses modèles/options (effort, thinking, fast mode) avant d'appliquer un réglage enregistré.

### Listes de modèles en direct
- Un modèle qu'un fournisseur ouvre au compte apparaît sans mise à jour de l'app ni du manifeste. Codex : `codex debug models`. Agents ACP : sonde `session/new`. Claude : la réponse du CLI à une requête de contrôle `initialize` (`--input-format stream-json`, sans tour ni token), lue avec le binaire et le `CLAUDE_CONFIG_DIR` de l'instance (`crates/fondation-providers/src/claude_models.rs`).
- Cache de 10 minutes par instance, relu derrière les appels de statut (jamais bloquant), tout de suite sur `POST /api/providers/refresh`, et par le démon toutes les 30 minutes. Délai de 15 s ; un échec garde la dernière liste.
- Liste Claude affichée : les modèles du CLI d'abord (décrits par le manifeste quand il connaît le slug ; sinon nom, efforts, Fast et contexte tirés de la réponse du CLI et du profil le plus récent de la même famille), puis les modèles `current` du manifeste que le CLI accepte. Sans doublon.
- Modèle par défaut Claude : celui du manifeste (ou de la config de l'instance), même absent de la liste du CLI (le CLI fait tourner des modèles qu'il ne liste pas). Seul un refus réel (`model_not_found` sans réponse) le change : le tour repart une fois sur le défaut du CLI ou, à défaut, le modèle courant de la même famille, avec un avis ; le défaut suit ce repli jusqu'à un succès sur le modèle refusé ou une liste du CLI qui le nomme. Le modèle enregistré d'un thread n'est jamais réécrit.
- Les apps relisent `GET /api/providers` à l'ouverture de Settings › Providers, à chaque reconnexion et au lancement (`refreshModels`).

---

## 4. Modes de Permissions & d'Interaction

### 4.1 Modes de permissions (`RuntimeMode`)
Configurables par défaut au niveau environnement, surchargés par projet, et modifiables par thread depuis le composer (`⌘⇧A`) :

| Mode | Comportement |
| --- | --- |
| **Supervised** | Demande validation humaine pour les commandes et modifications de fichiers. |
| **Auto-accept edits** | Approuve les éditions de fichiers ; demande encore pour les commandes risquées. |
| **Auto** | Utilise la revue automatique native du provider (actions courantes approuvées, actions risquées soumises à validation). |
| **Full access** | Exécute commandes et éditions sans prompt d'approbation (soumis au plafond `maxRuntimeMode`). |

- Les modes de permissions **n'empêchent jamais** un agent de poser une question de clarification (`user_input_request`).
- Les demandes d'approbation des **sous-agents** remontent inline dans le thread parent avec le nom du sous-agent (validation sans changer d'onglet).
- **Refus avec feedback :** répondre directement dans le composer pendant qu'une approbation est en attente permet de la refuser tout en guidant l'agent.

### 4.2 Modes d'interaction (`InteractionMode`)
Indépendants des permissions :
- **Default (Build / Code)** : exécution directe.
- **Plan (`/plan`)** : l'agent explore, pose des questions ciblées et produit une carte `proposed_plan` structurée, révisable et exécutable en un clic (optionnellement avec changement de modèle entre planification et implémentation).

---

## 5. Orchestration MCP & Toolkits exposés aux Agents

`fondationd` offre un serveur MCP authentifié (`/mcp`) permettant à un agent externe connecté via OAuth PKCE de piloter les fonctionnalités de l'application sans jamais perdre la résilience du tour si le serveur MCP est indisponible.

Les agents lancés par Fondation reçoivent des serveurs de session, chacun avec ses seuls outils : `fondation-browser`, `fondation-devices`, `fondation-secrets` (`request_secret`), `fondation-visuals` (`html_render`, `html_preview`, `html_read`, `media_send`), `fondation-memory`, `fondation-widgets`, et ceux que les réglages ou le type de fil ajoutent. Avec Codex, l'approbation d'un outil MCP s'affiche dans la carte d'approbation habituelle, avec le serveur et l'outil donnés par le protocole ; `fondation-visuals` et `fondation-secrets` n'en demandent pas, car l'un affiche seulement et l'autre pose déjà sa propre question. Un outil qui ouvre sa propre carte Fondation dans le mode du fil (`mail_send`, `secret_get`, `onepassword_get`, `widget_preview` et `widget_save`, les actions d'un bot en mode supervisé) n'en montre pas une deuxième. Les commandes d'un widget suivent le mode du fil : hors accès complet, une seule carte montre toutes les commandes nouvelles ou changées avec leur dossier, et le widget n'exécute que celles qui ont un oui ou que la personne a enregistrées dans l'app. En accès complet, Codex a tous les serveurs de la session sans demander, comme Claude ; les cartes de Fondation restent. Les outils de lecture se déclarent `readOnlyHint`. Les 16 toolkits ci-dessous sont ceux de `/mcp`, pour les agents externes connectés.

### Les 16 toolkits MCP à spécifier
| Toolkit | Rôle & outils exposés |
| --- | --- |
| `orchestrator` | `orchestrator_capabilities`, `delegate_task` (délégation multi-provider, worktree isolé, mode async/sync), `task_status`, `task_cancel` |
| `thread` | `fondation_thread_launch`, `create_threads`, `fondation_thread_read`, `fondation_thread_send`, `fondation_thread_organize` (settle/archive), `fondation_thread_handoff` |
| `project` | Lecture/création/configuration de projets, workspaces multi-dossiers |
| `worktree` | Création/inspection/nettoyage de worktrees Git |
| `pullRequests` | Création, lecture, checks CI, logs CI, relance CI, reviews, liaison PR ↔ thread, watch/unwatch |
| `issues` | Lecture, création, liaison d'issues (GitHub, Linear, Jira) |
| `environment` | `fondation_environment_links`, `fondation_environment_link`, `fondation_mcp_server_update`, gestion des machines liées |
| `preview` & `previewControls` | Navigateur partagé (`preview_status`, `preview_open`, `preview_snapshot`, `preview_evaluate`, capture/actions) |
| `device` | Simulateur iOS / Émulateur Android (`device_list`, `device_open`, `device_screenshot`) |
| `html` | Visuels & graphiques inline (`html_preview`, `html_render`, `html_read`) |
| `workflow` | Lancement, suivi et contrôle de workflows déclaratifs |
| `message` | Communication et notifications structurées / `request_secret` / `schedule_task` |
| `attachment` | Accès sécurisé aux pièces jointes hors workspace, envoi d'images, de vidéos et de sons (`media_send`) |
| `feedback` | Collecte de feedback structuré agent ↔ utilisateur |
| `theme` | Consultation/prévisualisation de thèmes (usage contrôlé) |
| `toolSearch` | Découverte paresseuse (`tool_search` / `tool_call`) pour ne pas saturer le contexte des modèles avec des centaines de schémas |

### Passerelle MCP Labs (`mcpGateway`)
- Mutualise l'authentification OAuth des serveurs MCP distants au niveau de l'environnement (un seul sign-in, partagé à tous les agents configurés), sans jamais exposer les tokens bruts dans les modèles de lecture ni sur HTTP non chiffré vers une autre machine.

---

## 6. Quotas, Limites & Résilience

- **Classification explicite `usage_limit` :** les erreurs de quota/rate-limit ne sont jamais noyées dans des erreurs génériques ; elles extraient `resetAt` et proposent :
  - **Auto-resume** à l'heure de reset (`OrchestrationV2LimitRecovery`),
  - **Snooze** du thread jusqu'au reset,
  - **Bascule de modèle / provider** en plein thread (via handoff de contexte portable).
- **Lecture directe des quotas d'abonnement :** lecture native par driver (`claudeUsage`, `codexUsage`, `antigravityUsage`) + sources HTTP configurables par l'utilisateur, affichées en direct dans la barre de statut et le composer.
- **Pièges cross-providers documentés à couvrir par des tests de replay :**
  1. Annulation précoce (*Early Stop*) avant `turn_started`.
  2. Travail de fond et sous-agents survivant à la fin d'un tour (empêcher le nettoyage idle de tuer la session).
  3. Clôture terminale obligatoire de tous les appels d'outils, sous-agents et requêtes en attente sur tout chemin de sortie (complétion, Stop, crash process).
  4. Chemins symlinkés (ex. `/tmp` → `/private/tmp` sur macOS) causant des divergences de `cwd`.
