# 02 — Catalogue fonctionnel exhaustif de T3 Code & Parité

Extraction exhaustive réalisée directement sur `pingdotgg/t3code` @ **`76e30113`**. Ce document sert de **checklist complète** pour garantir qu'aucune capacité de T3 Code n'est oubliée dans le clone Rust + macOS + iOS.

Légende de priorisation :
- **`MVP`** : Jalon 1 — utilisable au quotidien sur Mac + compagnon iOS en LAN, benchmarks vs T3.
- **`V1`** : Jalon 2 — remplacement quotidien complet de T3 Code (Mac + iOS + Remote).
- **`V2`** : Jalon 3 — parité écosystème complète (relais E2EE, preview browser, simulateurs, workflows, forges étendues).
- **`Ultra+`** : Amélioration native au-delà de T3 Code.
- **`Drop`** : Volontairement exclu (dette legacy ou spécifique à la stack Node/Clerk/Windows/Linux).

---

## 1. Domaines RPC complets (274 méthodes extraites)

| Domaine | Nb RPC | Capacités exactes extraites (`rpc.ts` / `orchestrationV2.ts`) | Cible |
| --- | --- | --- | --- |
| **Orchestration & Streams** | 23 | `dispatchCommand`, `launchThread`, `forceStopThread`, `stopWorkflow`, `getThreadProjection`, `getThreadFamily`, `getThreadTitles`, `getThreadLinkMetadata`, `getWorktreeThreadIds`, `getArchivedShellSnapshot`, `getOlderSettledThreads`, `getTurnItem`, `getTurnDiff`, `getFullThreadDiff`, `getNativeChildWork`, `getWorkflowScript`, `searchThreads`, `searchThread`, `searchThreadStream`, `subscribeShell`, `subscribeThread`, `subscribeCommandOutput`, `subscribePromptSuggestion` | **MVP** (cœur) / **V1** (search/family/suggest) |
| **Projets & Filesystem** | 22 | `projects.{listEntries, listIgnoredFiles, readFile, writeFile, searchContents, searchEntries, mutate, ensureScratch, createNew, createFromThread}`, `threads.moveWorkspace`, `filesystem.{browse, getMetadata}`, `workspace.{listFolders, scanFolders, taskFolder, addTaskFolderRepository, layoutCommands, approveLayoutCommands}`, `shell.openInEditor`, `projectClone.{start, cancel, retry}`, `subscribeProjectClones` | **MVP** (base) / **V1** (multi-dossiers, clone, layout) |
| **Assets & Attachments** | 4 | `assets.{createUrl, persistChatAttachments}`, `attachments.{createUploadUrl, delete}` | **MVP** (content-addressed BLAKE3) |
| **Git, VCS & Review** | 16 | `vcs.{init, pull, refreshStatus, listRefs, createRef, switchRef, createWorktree, removeWorktree}`, `subscribeVcsStatus`, `git.{runStackedAction, resolvePullRequest, preparePullRequestThread}`, `review.{getBranchCommits, getDiffPreview, getDiffFileContents}` | **MVP** (diff/status) / **V1** (worktrees/stacked/review) |
| **Pull Requests & Source Control** | 42 | `pullRequests.*` (list, stats, filters, summary, routing, stack, linkedThreads, detail, preview, checks, activity, reviewGuide + generate, threadComments, diffFileContents, filesViewed, changeBreakdown, runAction, update, comment, submitReview, replyToThread, resolution, reactions, reviewers, labels, subscribeRefreshes), `sourceControl.*` (lookup, clone, publish, signIn, starred, star) | **V1** (GitHub PR complet) / **V2** (autres forges, stack, review guide) |
| **Issues & Trackers** | 14 | `issues.{list, detail, comments, templates, candidates, create, comment, update, setState, react, linkedThreads}`, `issueTrackers.{list, connect, bindProject}` | **V2** (GitHub Issues, Linear, Jira) |
| **Terminaux PTY** | 7 | `terminal.{open, attach, observe, write, resize, clear, close}` | **V1** (grille VT serveur `vte` / `libghostty-vt`) |
| **Providers, Auth, Install & ACP** | 37 | `provider.auth.*` (start, complete, respond, cancel, removeMethod, logout, subscribe), `provider.install.*` (start, cancel, subscribe, remove), `provider.chatgpt.*`, `provider.mcpSignIn.*`, `mcpGateway.*`, `mcpApps.*`, `tools.{list, agentMcpServers}`, `agentSessions.{scan, import}`, `server.*AcpRegistry*` (11 RPC), `provider.uploadFeedback`, `provider.consumeResetCredit` | **MVP** (Claude) / **V1** (Codex, ACP, import, MCP gateway) |
| **Preview Browser** | 9 | `preview.{open, resize, adjust, close, list, clearProfile, reportProfiles, reportStatus, stopLocalServer}` | **V2** (`WKWebView` + tunnel SOCKS5 loopback) |
| **Devices (iOS Sim / Android Emu)** | 10 | `device.{configure, list, testHost, easAccount, simlockIdentity, open, close, shutdown, detail, action}` | **V2** (Simulateur iOS natif macOS + hôte SSH) |
| **Peer Links & Handoff** | 14 | `peerLinks.{list, names, link, unlink, answerRequest, subscribeThread, threadHistoryPage, threadItem, pairClient, pairLink}`, `threadHandoff.{options, start, cancel, adopt}` | **V2** (multi-Mac / VPS) |
| **Workflows & Scheduled Tasks** | 19 | `workflows.{subscribe, counts, get, about, answer, resume, cancel, getDefinition, saveDefinition, deleteDefinition}`, `scheduledTasks.{subscribe, upsert, setEnabled, delete, runNow, rotateWebhookToken, listWebhookDeliveries, getWebhookDelivery}` | **V2** |
| **Secrets, Guest Share & Feedback** | 3 | `secrets.answerRequest`, `agentFeedback.answerRequest`, `guestShare.create` | **V1** (secrets) / **V2** (guest share) |
| **Serveur, Settings, Diagnostics & Usage** | 37 | `server.{probe, getConfig, getSettings, updateSettings, refreshProviders, updateProvider, updateServer*, commitDesktopUpdate, upsertKeybinding, removeKeybinding, getDatabaseStorage, reclaimDatabaseSpace, runStorageCleanup, getStorageCleanupReport, getTraceDiagnostics, getProcessDiagnostics, getHostResources, getProcessResourceHistory, getResourceTelemetryHistory, retryResourceTelemetry, checkOtlpEndpoint, listTextGeneratorModels, prepareTriage, signalProcess, reportClientActivity, getUsageSummary, refreshUsageRates, discoverSourceControl, checkSecretSource, getNpmRelease, getProviderRuntimeModeLimits}`, `cloud.{getRelayClientStatus, installRelayClient}` | **MVP** (probe/config/settings) / **V1** (usage/diagnostics/cleanup/triage) |

---

## 2. Catalogue complet des 86 outils MCP (16 Toolkits)

Ces outils sont exposés sur le serveur MCP interne de chaque thread (et sur `/mcp` OAuth PKCE pour les agents externes) :

| Toolkit | Outils exacts | Cible |
| --- | --- | --- |
| `orchestrator` (22) | `orchestrator_capabilities`, `delegate_task`, `task_status`, `task_cancel`, `create_threads`, `t3_thread_list`, `t3_thread_read`, `t3_thread_send`, `t3_thread_update`, `t3_thread_interrupt`, `t3_thread_force_stop`, `t3_thread_wait`, `t3_thread_handoff`, `t3_background_wait`, `t3_environment_links`, `t3_environment_link`, `t3_environment_unlink`, `request_secret`, `schedule_task`, `list_scheduled_tasks`, `delete_scheduled_task`, `t3_workflow_stop` | **V1** (délégation, threads, secrets) / **V2** (links, schedules, workflows) |
| `thread` (9) | `t3_thread_organize`, `t3_thread_configure`, `t3_thread_search`, `t3_thread_group`, `t3_thread_transfer`, `t3_pending_request`, `t3_queue`, `t3_submit_output`, `run_scheduled_task_now` | **V1** |
| `project` (8) | `t3_project_list`, `t3_project_read`, `t3_project_create`, `t3_project_update`, `t3_project_delete`, `t3_project_clone`, `t3_thread_launch`, `t3_thread_import` | **V1** |
| `worktree` (3) | `t3_worktree_list`, `t3_worktree_status`, `t3_worktree_handoff` | **V1** |
| `pullRequests` (18) | `pull_request_list`, `pull_request_read`, `pull_request_create`, `pull_request_update`, `pull_request_merge`, `pull_request_review`, `pull_request_respond`, `link_pull_request`, `link_pull_requests`, `unlink_pull_request`, `unlink_pull_requests`, `list_thread_pull_requests`, `watch_pull_request`, `unwatch_pull_request`, `ci_logs`, `ci_rerun`, `read_pull_request_guide`, `write_pull_request_guides` | **V1** (base PR + CI) / **V2** (guides/stack) |
| `issues` (8) | `list_issues`, `read_issue`, `create_issue`, `comment_on_issue`, `set_issue_state`, `link_issue`, `unlink_issue`, `list_thread_issues` | **V2** |
| `preview` & `previewControls` (14) | `preview_status`, `preview_open`, `preview_navigate`, `preview_snapshot`, `preview_act`, `preview_evaluate`, `preview_dialog`, `preview_resize`, `preview_set_appearance`, `preview_wait_for`, `preview_recording_start`, `preview_recording_stop`, `t3_preview_list`, `t3_preview_close` | **V2** |
| `device` (4) | `device_list`, `device_open`, `device_screenshot`, `device_close` | **V2** |
| `environment` (4) | `t3_environment_read`, `t3_environment_preferences_update`, `t3_mcp_servers_read`, `t3_mcp_server_update` | **V1** |
| `attachment` (3) | `t3_attachment_prepare_upload`, `t3_attachment_discard`, `t3_thread_send_attachments` | **V1** |
| `html` (2) | `html_preview`, `html_render` (visuels/graphiques inline sandboxés) | **V2** |
| `workflow` (1), `feedback` (1), `theme` (2), `toolSearch` (2) | `t3_workflow`, `t3_feedback`, `t3_theme_read`, `t3_theme_set`, `tool_search`, `tool_call` | **V1** (`tool_search`) / **V2** |

---

## 3. Types d'éléments de Timeline (`TurnItem`) & Événements Orchestration

Tous les 24 types d'items rendus dans le fil d'un thread (doivent avoir un rendu natif SwiftUI dédié sur Mac et iOS) :

- **Conversation :** `user_message`, `assistant_message`, `reasoning`, `notification`, `system_notice`, `error`
- **Exécution & Outils :** `command_execution` (sortie live via `CommandOutputHub`), `file_change`, `file_search`, `web_search`, `dynamic_tool`, `subagent`
- **Planification :** `proposed_plan` (carte approuvable/éditable), `todo_list`
- **Interactions bloquantes :** `approval_request` (inclut push hooks Git & sous-agents), `user_input_request` (questions QCM + texte libre), `secret_request`, `link_request`, `handoff_request`, `feedback_request`
- **Cycle de vie & Git :** `checkpoint`, `compaction` (inclut compaction en arrière-plan sur fork), `handoff`, `fork`, `thread_created`, `run_interrupt_request`, `run_interrupt_result`

---

## 4. Intégrations & Écosystème

| Catégorie | T3 Code (`76e30113`) | Cible Rust + Apple |
| --- | --- | --- |
| **Providers Agents** | Claude Code, Codex, ACP générique + ACP Registry, OpenCode, Antigravity, Cursor, Grok Build, Kiro, Pi, Muse Code, fx, Replay/Evalbot | **MVP :** Claude Code + Replay · **V1 :** Codex (`codex app-server`), ACP strict + Registry (couvre Antigravity, OpenCode, Kiro, Pi, etc.) · **V2 :** OpenCode HTTP, Sidecar Node optionnel si SDK TS uniquement |
| **Forges Source Control** | GitHub, GitLab, Bitbucket, Azure DevOps, Forgejo, GitCafe, Cursor Origin, TanStack Source | **V1 :** GitHub · **V2 :** GitLab, Forgejo, Bitbucket |
| **Issue Trackers** | GitHub Issues, Linear, Jira | **V2 :** GitHub Issues, Linear, Jira |
| **Secret Providers** | 1Password (Service Account & Connect) | **V1 :** Apple Keychain natif + 1Password CLI/SDK |
| **Voix & Audio** | `native/apple-speech` (Swift), OpenAI, xAI, OpenRouter, ElevenLabs, `readAloud` | **V1 :** Apple Speech natif (on-device, zéro latence) + `AVSpeechSynthesizer` · **V2 :** cloud STT/TTS |
| **Remote & Tunnels** | LAN, Tailscale, SSH, T3 Connect (Clerk + Cloudflare Workers + `cloudflared` PQ) | **MVP :** LAN + QR Ed25519 · **V1 :** Tailscale (passif) + SSH · **V2 :** Relais E2EE (Noise/MLS) + QUIC + APNs |

---

## 5. Réglages, Politiques, Raccourcis & CLI

### 5.1 Réglages (3 niveaux strictement isolés)
- **Serveur (107 clés → simplifié en ~45 clés propres) :** favoris & ordre des modèles, politique de nettoyage worktrees & stockage (`worktreeKeepWhen`, `afterDays`, `onMerge`, `onDelete`, `fastWorktreeCheckout`), streaming, `keepAwakeWhileAgentsWork`, `requireConnectDeviceApproval`, accès Preview/Device, voix, activité de fond (`BackgroundActivitySettings` : intervalles fetch/health, pause sur batterie/écran verrouillé), générateurs de texte (titres, commit/PR, review guides), sources de quota HTTP, OTLP.
- **Client (93 clés → natif `UserDefaults`/iCloud optional) :** notifications, thème & opacité sidebar transparente, largeur chat, profils browser, raccourcis locaux, confirmations, load balancing, affichage quotas/effort.
- **Projet (37 surcharges) :** modèle/permissions/env par défaut, worktree depuis `origin`, submodules, `autoPull`, scripts de setup/settle (approuvés humainement), style de rédaction PR/commit, nommage de branche, auto-settle.
- **Managed Policy :** plafond `maxRuntimeMode`, restriction providers/relais.

### 5.2 Raccourcis clavier (72 commandes T3)
Couverture complète via `KeyEquivalent` / menu macOS natif + palette `⌘K` : navigation threads/projets, création/archive/settle/snooze/pin, `⌘⇧A` permissions, `⌘⇧P` Plan, `⌘\` panneau droit, `⌘J` terminal, `⌘F` recherche chat & terminal, pop-out fenêtre, diff scope/next-file/mark-viewed, citation de sélection, dictée vocale.

### 5.3 CLI (`fondation`, inspiré des 36 modules de `apps/server/src/cli/`)
- **MVP :** `fondation up [--share]`, `fondation pair`, `fondation auth`, `fondation doctor`, `fondation bench`
- **V1 :** `fondation service install|start|stop|status` (`launchd`), `fondation thread list|read|send|configure|launch`, `fondation project`, `fondation trace`, `fondation update`
- **V2 :** `fondation connect`, `fondation workflow`, `fondation triage`, `fondation browser`, `fondation ssh-helper`

---

## 6. Ce qu'on laisse volontairement de côté (`Drop`)

- **Tables SQLite V1 legacy (`projection_*`, `orchestration_events` v1) :** on démarre directement sur un schéma V2 propre sans porter 136 migrations historiques.
- **Clerk obligatoire :** remplacé par identité locale Ed25519 + QR code + relais E2EE optionnel sans compte.
- **Electron, Chromium embarqué, `node-pty`, React Native, Nitro bridge, `pdf.js`, `sql.js`, `katex` JS :** remplacés par Rust + SwiftUI/AppKit/UIKit + `PDFKit` + `WKWebView` système.
- **Workarounds OS non-Apple au MVP/V1 :** Windows `conhost.exe`, Linux Hyprland/KDE snap-shot (l'architecture Rust reste portable pour Linux/Windows en V2, mais les clients V1 sont 100 % Apple : macOS, iOS, iPadOS, watchOS).
