# Simplification et unification de l'interface (Mac + iOS)

Décision de Quentin, 2026-12-17. Mode simple par défaut. Un interrupteur **Advanced settings** dans About rend toute l'interface T3. Goût : minimal, Apple natif, Liquid Glass. Mac et iOS : mêmes noms, mêmes groupes, mêmes composants, même texte.

Dépendances posées par d'autres agents (ne pas réécrire ici) :
- `UIMode` (simple / advanced) et le modificateur `.advancedOnly()` : un seul drapeau partagé, lu sur les deux plateformes.
- Centre de notifications unifié : une bannière, une boîte de réception, notifications système pour approbations et événements de connexion. Les approbations sortent des réglages.

Règles valables pour tout le plan :
1. Le mode simple **cache**, il ne réinitialise rien. Une valeur réglée en mode avancé reste active en mode simple.
2. Un réglage caché reste trouvable par la recherche. Le résultat affiche « Advanced setting » et un bouton qui ouvre About > Advanced settings.
3. Un lien profond (`FONDATION_SETTINGS_PAGE`, palette, notification) vers une page avancée l'ouvre quand même. Les lignes `.advancedOnly()` y restent cachées, avec une ligne d'aide en bas de page.
4. Un seul mot par concept, sur les deux plateformes (voir section 4).
5. Aucun fichier exclu (section 7) n'est modifié.

---

## 1. Inventaire

Comptes obtenus par grep sur les constructeurs de contrôles (Button, Toggle, Picker, Menu, TextField, SSwitch, MSSwitch, MSLinkRow, MSActionRow, NavigationLink). Ordre de grandeur, pas un audit ligne à ligne.

### 1.1 Réglages Mac

29 groupes (`SettingsPage`, `apple/Apps/FondationMac/Sources/T3SettingsView.swift:6`) rangés dans 11 pages (`SettingsDestination`, `T3SettingsView.swift:234`). Environ 540 contrôles, environ 250 réglages nommés (`keywords`, `T3SettingsView.swift:167`).

| Page actuelle (Mac) | Groupes | Fichiers principaux | Contrôles |
|---|---|---|---|
| Account | connect, environments, sharing, secrets | AccountConnectSettingsPage.swift, SettingsPagesSystem.swift:351 et :661, SettingsEnvironmentsExtras.swift, EnvironmentLinkMap.swift, SettingsW3Secrets.swift | ~85 |
| General | general, labs, keybindings | SettingsPagesGeneral.swift:22, SettingsPagesSystem.swift:957, SettingsKeybindings.swift, SettingsBackgroundActivity.swift | ~45 |
| Notifications | notifications | SettingsNotifications.swift (exclu, agent notifications) | ~8 |
| Appearance | appearance | SettingsPagesGeneral.swift:116, AccentPaletteCards.swift, MacThemePicker.swift, ThemeEditorSheet.swift | ~30 |
| Chat & voice | chat, voice | SettingsPagesGeneral.swift:550 et :706, SettingsVoice*.swift, SettingsW3Voice.swift, SettingsReadAloud.swift | ~55 |
| Providers & tools | customize, providers, tools, connectors, memory | SettingsNavCards.swift, SettingsProviders*.swift, SettingsPageTools.swift, MacConnectors.swift, SettingsMemory.swift, SettingsAcp.swift, SettingsProviderModels.swift, BrowserCookie*.swift | ~95 |
| Threads & projects | threads, projects, worktrees, scheduled, bots | SettingsPagesAgents.swift:7 et :890, SettingsPagesSystem.swift:198, SettingsScheduledEditor.swift, SettingsBots.swift, SettingsProjectsExtras.swift, SettingsW3Projects.swift | ~120 |
| Git & pull requests | sourceControl, diffs | SettingsPagesSystem.swift:15, SettingsPagesGeneral.swift:614, SettingsW3ProviderSources.swift | ~40 |
| Browser & devices | browser, devices, snapshots | SettingsPagesAgents.swift:379 et :628, SettingsSnapShots.swift, SettingsDeviceHosts.swift, SettingsW3Devices.swift | ~45 |
| Data & storage | maintenance, archive | SettingsPagesSystem.swift:787 et :1099, SettingsDiagnostics.swift, SettingsTraceDiagnostics.swift | ~25 |
| About | about | SettingsPagesSystem.swift:1017, SettingsAboutExtras.swift | ~6 |

### 1.2 Réglages iOS

Accueil `MobileSettingsHome.swift:100` : carte compte, carte Customize, onglets masqués, puis 10 entrées (`MSHomeIndex.main`, `MobileSettingsHome.swift:32`). 28 pages finales (`MSHomeIndex.leaves`, `MobileSettingsHome.swift:46`), routées par `MobileSettingsPage` (`MobileSettingsPages.swift:17`). Environ 220 contrôles.

| Entrée actuelle (iOS) | Contenu | Fichiers | Contrôles |
|---|---|---|---|
| Account (carte) | Fondation Account | MobileAccountScreens.swift | ~11 |
| Customize (carte) | Providers, Skills, MCP servers, Memory, Widgets, Connectors | MobileSettingsCustomize.swift, MobileSettingsProviders.swift, MobileSettingsMemory.swift, MobileConnectors.swift, MobileCustomWidgets.swift | ~30 |
| General | Language, Project grouping, Sidebar, New threads, plus Chat, Thread rows, Navigation tabs, Keyboard | MobileSettingsPages.swift:63, :381, :425, :469, MobileSettingsSwipeActions.swift | ~25 |
| Notifications | exclu, agent notifications | MobileSettingsNotifications.swift | ~13 |
| Voice | dictée, modèles, lecture à voix haute | MobileSettingsVoice.swift, MobileSettingsDictation.swift, MobileSettingsSpeechModels.swift, MobileSettingsReadAloud.swift, MobileSettingsGlobalVoice.swift | ~50 |
| Appearance | schéma, thème, texte, terminal, code | MobileSettingsPages.swift:102, MobileThemePicker.swift | ~15 |
| Workspace (hub) | Projects, Threads, Scheduled tasks, Source control & issues, Worktrees | MobileSettingsPages.swift:704, :830, :1024, :1058, :1189, MobileSettingsSourceControl*.swift, MobileSettingsTaskEditor.swift | ~45 |
| Security and login (hub) | Fondation Account, Remote control | MobileSettingsHome.swift:389 | 2 liens |
| Remote control | Environments | MobileEnvironments.swift, MobileSettingsEnvironmentDetail.swift, MobileSettingsEnvUpdate.swift | ~13 |
| Storage (hub) | Client storage, Database | MobileSettingsPages.swift:1402, MobileSettingsDatabaseStorage.swift | ~5 |
| Data controls (hub) | Archived threads, Auto-settle | MobileSettingsHome.swift:396 | 2 liens |
| Diagnostics (hub) | Crash reports, Maintenance, Labs, About | MobileSettingsDiagnostics.swift, MobileSettingsPages.swift:1279, :1319, :1377 | ~12 |

### 1.3 Écrans hors réglages

| Écran | Mac (fichier, contrôles) | iOS (fichier, contrôles) |
|---|---|---|
| Accueil, premier lancement | WelcomeView.swift (47), FirstRunGate.swift, WelcomeConnectSection.swift | MobileMiscWelcome.swift (2), MobileWhatsNew.swift |
| Navigation principale | FondationMacApp.swift sidebar (~108 dans le fichier), SidebarAccountBar.swift (18), Sidebar*.swift | MobileNativeRoot.swift (40, onglets `MobileTab` :11), MobileNativeTabs.swift (21), MobileScreensIPad.swift (13, onglets :72) |
| Liste des fils | FondationMacApp.swift, ShellViews.swift (33), T3Chrome.swift | MobileChatsList.swift (111), MobileChatsOrganized.swift (9), MobileShell.swift (57) |
| Aucun projet | ShellNoProject.swift (5) | MobileHome.swift (5), MobileScreensIPad.swift:71 |
| Fil + timeline | TimelineAppKit.swift, TimelineThreadHeader.swift (4), GitActionsT3.swift (24) | MobileTimelineCollection.swift, MobileThreadGit.swift (29) |
| Composer | ComposerControls.swift (37), ComposerTriggers.swift (31), ComposerTimelineExtras.swift (49), ModelPickerMinimal.swift (12) | MobileComposerViews.swift (42), MobileThreadComposerControls.swift (8), MobileThreadB1NewTask.swift |
| Panneaux | 9 surfaces (`RightSurface`, FondationMacApp.swift:18), PanelTabStrip.swift (10), PanelExtras.swift (38) | MobilePanels.swift (31), MobileScreensTerminal.swift (22), MobileScreensBrowser.swift (71), MobileMiscFiles.swift (52) |
| Pull requests, Issues | ActivityPages.swift (95), PullRequestDetailPage.swift (122), IssueDetailPage.swift (46) | MobilePRList.swift (34), MobilePRDetail.swift (62), MobileMiscIssues.swift (36) |
| Usage | UsageExtras.swift (16), UsageLimitsSetup.swift, SidebarLimitRing.swift | MobileUsage.swift (10), MobileScreensUsageLimits.swift (10), MobileUsageRing.swift |
| Workflows, Health | WorkflowLinks.swift, MacHealthPage.swift | MobileMiscWorkflows.swift (17), MobileHealthScreen.swift |
| Bots, Automations | BotPage.swift + Bot*.swift, AutomationPage.swift (38), BotsMenuBar.swift | MobileBotsList.swift, MobileBotPage.swift, MobileAutomations.swift (35) |
| Palette | Palette.swift (7) | MobileMiscCommandPalette.swift (9) |
| Ajouter un projet | AddProjectSheet.swift (10) | MobileScreensAddProject.swift (15) |

---

## 2. Écran par écran : simple, avancé, fusions, renommages

Notation : **S** = visible en mode simple. **A** = `.advancedOnly()`. **F** = fusion. **R** = renommage.

### 2.1 Navigation principale

| Élément | Mac aujourd'hui | iOS aujourd'hui | Choix unifié |
|---|---|---|---|
| Entrées racine | Sidebar : fils + pied (Settings, PRs, Issues) + sections Automations, Bots + barre compte | iPhone : Chats, PRs, Usage, Settings, compose. iPad : Chats, PRs, Issues, Settings | **S** : Chats, Settings, bouton New chat. **A** : Pull requests, Issues, Usage, Workflows, Health, Automations, Bots |
| Nom des PR | « Pull requests » | « PRs » (`MobileSettingsPages.swift:427`) | **R** « Pull requests » partout |
| Onglet Usage iPhone | absent (menu compte) | onglet | **A**. En simple, Usage vit dans Settings > Account |
| Onglet Issues | icône pied de sidebar | iPad seulement | **A** sur les deux, même position (après Pull requests) |
| Menu compte (`SidebarAccountBar.swift:505`) | Account settings, Machines, Usage, Settings, Sign out | carte compte + Log out | **S** : Account, Usage, Settings, Sign out. **F** Machines dans Account (Computers). **R** « Sign out » partout (iOS dit « Log out ») |
| Témoin de santé (`ShellViews.swift:642`) | ligne d'alerte + point | `MobileConnectionFailedPill` (`MobileShell.swift:2539`) | Alertes : centre de notifications (autre agent). Le point de santé : **A** |
| Pilule d'annulation (`T3Chrome.swift:1444`) | oui | `MobileUndoNotice` | **S** sur les deux, même texte (« Archived. Undo ») |

### 2.2 Liste des fils

| Élément | Choix |
|---|---|
| Recherche, New chat, groupes par projet, fil sélectionné, état (en cours, terminé, erreur) | **S** |
| Section « Working » en tête | **S** (réglage `Pref.workingSection` reste en **A**) |
| Snooze, groupes de fils, réordonner les projets, multi-sélection, aperçu au survol (`ShellViews.swift:874`), filtres de portée projet (`T3Chrome.swift:1335`) | **A** |
| Actions de ligne (balayage iOS, menu contextuel Mac) | **S** : Pin, Rename, Archive, Delete. **A** : Settle, Snooze, Move, Fork, Link, Copy ID |
| Libellé « Settle » | **A**. En simple, l'action visible est « Archive » |

### 2.3 Fil, timeline, composer

| Élément | Choix |
|---|---|
| Titre du fil, projet, bouton Stop, messages, pièces jointes, lien de PR créé | **S** |
| Appels d'outils | **S** replié dans la ligne « Worked for… » (`T3Chrome.swift:311`, `T3MobileChrome.swift:196`). Détail déplié au toucher |
| Minimap (`T3Chrome.swift:1568`), raisonnement en flux, points de contrôle, badges d'environnement liés (`ThreadLinkBadge.swift:6`), menu Git du titre (`GitActionsT3.swift`) | **A** |
| Composer **S** | champ, pièce jointe, micro, modèle (sélecteur minimal `ModelPickerMinimal.swift`), envoyer / arrêter |
| Composer **A** | effort, mode de permission, choix workspace / worktree, environnement, menu slash des skills, citations, file d'attente, side chat |
| Jauge d'usage dans le composer | **S** seulement quand le seuil d'alerte est dépassé |
| Libellé du bouton de création | **R** « New chat » partout (Mac « New thread », iOS « New task » et « New chat ») |

### 2.4 Panneaux (Mac droite, iOS feuilles)

| Surface | Choix | Nom unifié |
|---|---|---|
| Diff | **S** | « Changes » |
| Files | **S** | « Files » |
| Terminal | **S** | « Terminal » |
| Browser | **S** | « Preview » |
| Pull request, Linked items, Device, Side chat, Subagents | **A** | inchangés |

Même ordre sur les deux : Changes, Files, Terminal, Preview, puis les surfaces avancées.

### 2.5 Pages secondaires

| Page | Choix |
|---|---|
| Pull requests, Issues, PR detail, Issue detail | **A** en entrée de navigation. Un lien de PR dans un fil ouvre quand même la page |
| Usage | **S** via Settings > Account > Usage, contenu réduit : jauge, réinitialisation, plan. Graphiques par modèle et réglages de limites : **A** |
| Workflows, Health, Bots, Automations, barre de menus Bots (`BotsMenuBar.swift`) | **A** |
| Palette (⌘K, iOS) | **S**. Les commandes avancées n'apparaissent qu'en mode avancé |
| Accueil premier lancement | **S** en 3 étapes identiques Mac et iOS : 1 Sign in, 2 Connect an AI provider, 3 Add a project (ou Pair this iPhone sur iOS). Import T3, téléphone, bots : **A** ou plus tard |
| Ajouter un projet | **S** : Choose folder, Clone from GitHub. Options de clone (hôtes, dossiers) : **A** |

---

## 3. Architecture des réglages

### 3.1 Mode simple : 6 sections, même ordre, mêmes icônes SF

| # | Section | Icône SF | Contenu simple |
|---|---|---|---|
| 1 | Account | `person.crop.circle` | Profil, Sign in / Sign out, Computers (liste des machines), Usage |
| 2 | General | `gearshape` | Language, Appearance (Color scheme, Theme, Text size), Send with, Voice (Dictation, Read aloud), Ask before deleting |
| 3 | Notifications | `bell` | Contenu défini par l'agent notifications |
| 4 | Agents | `sparkles` | AI providers (connexion, état), Default model, Permissions, Connectors, Memory |
| 5 | Projects | `folder` | Liste des projets, GitHub account, Archived chats |
| 6 | About | `info.circle` | Version et mise à jour, Mobile app / Desktop app, Privacy policy, Licenses, **Advanced settings** (interrupteur) |

Mac : une seule colonne de 6 entrées dans la barre latérale des réglages. iOS : 6 lignes dans un seul groupe sous la carte compte. La carte « Customize » iOS (`MobileSettingsHome.swift:193`) et la carte « Customize Fondation » Mac (`SettingsNavCards.swift`) disparaissent : leur contenu vit dans Agents.

### 3.2 Mode avancé : les 6 mêmes sections, plus 4

Les 6 sections gardent leur nom et leur place. Chacune gagne ses lignes **A**. Sous un séparateur « Advanced » :

| # | Section | Icône SF | Groupes T3 |
|---|---|---|---|
| 7 | Git & pull requests | `arrow.triangle.branch` | sourceControl, diffs, worktrees |
| 8 | Browser & devices | `globe` | browser, devices, snapshots (remote desktop : fichiers exclus, inchangés) |
| 9 | Automations & bots | `clock` | scheduled, bots |
| 10 | Data & storage | `internaldrive` | maintenance, client storage, database, diagnostics, crash reports |

Labs passe dans About (bloc **A**). Keybindings passe dans General (bloc **A**, Mac seulement).

### 3.3 Correspondance de chaque groupe T3

Toute ligne non citée en **S** est **A** dans la section indiquée.

| Groupe T3 (Mac `SettingsPage` / iOS page) | Section | Lignes **S** | Lignes **A** (résumé) |
|---|---|---|---|
| connect / Fondation Account | 1 Account | Sign in (Apple, GitHub, passkey), profil, Sign out | Enable Fondation Connect, relay, Require approval for new devices, Connect devices, Machines waiting to join, Registered servers, Passkey management. Approve / Revoke : centre de notifications |
| environments / Remote control | 1 Account | Computers : liste avec état, Add computer | Map, Load balancing, Pull request sharing, détails SSH, mise à jour d'environnement |
| sharing / Security and login | 1 Account | aucune | Network access, MCP URL, Preview tunnel, Authorized clients, Pairing link, QR |
| secrets | 1 Account | aucune | 1Password, Secret providers, variables |
| usage (page) | 1 Account | Usage : jauge, réinitialisation | graphiques, fournisseurs d'usage, réglage des limites |
| general / General | 2 General | Language | Navigation entries, Project grouping, Project order, Working section, Time format, Quit shortcut, Terminal close confirmation, Unpin confirmation |
| confirmations | 2 General | **F** « Ask before deleting or archiving » (écrit `confirmArchive` et `confirmDelete`) | les 4 confirmations séparées |
| appearance / Appearance | 2 General | Color scheme, Theme, Text size | Contrast, Glass opacity, Chat width, HTML preview width, Thread details, Sidebar thread rows, Effort display, Render math, Panel animations, Environment identification, Composer context, Translucent sidebar, toutes les polices, Word wrap, éditeur de thème, Working indicator |
| chat / Chat, Keyboard | 2 General | **F** « Send with » (Mac Send shortcut, iOS Return key) | Rich text composer, Model picker, Model label, Skills in slash menu, Follow-up behavior, Open subagents in, Tool calls in chat, Screen reader, Attachments, Feedback |
| Thread rows, Navigation tabs, Swipe actions (iOS) | 2 General | aucune | toutes |
| voice / Voice | 2 General | Dictation (shortcut Mac, accès micro iOS), Read aloud on/off | Transcribe with, modèles, Silence filtering, Remove filler words, Dictionary, Clean up transcripts, Speech provider, cloud, micros, Word timing, clé API |
| keybindings | 2 General | aucune | tout (Mac) |
| notifications | 3 Notifications | défini par l'agent notifications | idem |
| customize | 4 Agents | supprimé (carte de navigation) | |
| providers / Providers | 4 Agents | liste des fournisseurs : Sign in, Install, état ; comptes Claude | Update all, Add provider, Binary path, Launch arguments, CODEX_HOME, Models, Usage providers, Text generators, Provider health check interval, Compact idle threads, ACP, cookie import, variables d'environnement |
| threads / Threads | 4 Agents | Default model, Permissions | Fallback model, Workspace, Add project starts in, Clone into host folders, Snooze, Usage limits, Auto-settle, Stream reasoning, Automatic checkpoints, Permission ceiling, Text generation, Thread title instructions, Response streaming, Preview browser |
| connectors / Connectors | 4 Agents | liste et interrupteurs par source | permissions détaillées |
| memory / Memory | 4 Agents | Use memory in new chats, Back up now | GitHub repository, Private repository, Exclude from backup, MEMORY.md |
| tools / MCP servers, Skills (iOS) | 4 Agents | aucune | tout |
| Widgets | 4 Agents | aucune | tout |
| projects / Projects | 5 Projects | liste, Name, Pin, Remove project, Add project | Import projects and threads, Default branch, Automatically pull, Setup script, New threads model / workspace, Remove checkout, Actions, Favorite editor |
| sourceControl / Source control & issues | 5 Projects (S) puis 7 Git (A) | GitHub account (connexion) | Automatically pull, Remove agent credits, Default merge method, Git, Jujutsu, GitLab, Bitbucket, Azure DevOps, Linear, Jira, Review guides, writer models |
| archive / Archive, Data controls | 5 Projects | Archived chats : liste, Restore | |
| diffs | 7 Git | aucune | tout |
| worktrees / Worktrees | 7 Git | aucune | tout |
| browser | 8 Browser & devices | aucune | tout |
| devices | 8 Browser & devices | aucune | tout |
| snapshots | 8 Browser & devices | aucune | tout |
| scheduled / Scheduled tasks | 9 Automations & bots | aucune | tout |
| bots | 9 Automations & bots | aucune | tout |
| maintenance / Maintenance | 10 Data & storage | aucune | Provider update checks, Resume after restart, Keep awake, Background activity, Delete old artifacts / logs, Diagnostics |
| Client storage, Database, Crash reports (iOS) | 10 Data & storage | aucune | tout |
| about / About | 6 About | Version, mise à jour, Mobile app, Privacy policy, Licenses, Advanced settings | Copy version, version du daemon, Welcome page |
| labs / Labs | 6 About | aucune | tout |

Effet : environ 30 contrôles visibles en mode simple (contre ~540 Mac et ~220 iOS).

### 3.4 Barre de portée et réinitialisation

- `SScopeBar` (`SettingsComponents.swift:1405`, « Applying settings for… ») : **A**. En simple, la portée est toujours « This computer, all projects ».
- « Restore device defaults » (`SettingsPage.deviceKeys`) : **A**.

---

## 4. Vocabulaire unifié

| Concept | Mac aujourd'hui | iOS aujourd'hui | Mot unique |
|---|---|---|---|
| Conversation avec l'agent | thread | chat, thread, task | **chat** dans l'UI (le code garde `thread`). Voir décision D1 |
| Créer | New thread | New chat, New task | **New chat** |
| Machine / environnement | Remote control, Environments, Machines | Remote control, Environments | **Computers** (Advanced garde « Environment » dans les détails techniques) |
| Compte | Account, Fondation Connect, Account settings | Fondation Account, Account | **Account** |
| Se déconnecter | Sign out | Log out | **Sign out** |
| Fournisseurs IA | Providers | Providers | **AI providers** |
| Archivage | Archive, Settle | Archive, Settle, Data controls | **Archive** (simple). Settle : **A** |
| Pull requests | Pull requests | PRs | **Pull requests** |
| Sécurité | Sharing & access, Security and login | Security and login | **Sharing & access** (A, dans Account) |
| Stockage | Storage and diagnostics, Maintenance | Storage, Diagnostics, Maintenance | **Data & storage** |

Règles d'écriture : majuscule au premier mot seulement, verbe d'action sur les boutons, pas de jargon (« Relay », « Daemon », « MCP ») en mode simple, sous-titres d'une ligne au plus.

---

## 5. Incohérences Mac / iOS et choix

| Sujet | Mac | iOS | Choix |
|---|---|---|---|
| Nombre et ordre des sections | 11 pages en 4 groupes | 10 entrées + 2 cartes + hubs | Section 3, identique |
| Hubs intermédiaires | aucun (groupes empilés sur une page) | Workspace, Security and login, Storage, Data controls, Diagnostics | Supprimer les hubs iOS. Une section = une page qui défile, comme sur Mac |
| Icône Voice | `mic` | `waveform` | `mic` |
| Icône Archive | `tablecells` | `archivebox` | `archivebox` |
| Icône Git | `arrow.branch` (page) et `arrow.triangle.branch` | `arrow.triangle.branch` | `arrow.triangle.branch` |
| Icône Computers | `dot.radiowaves.left.and.right` | idem | `desktopcomputer`. Bots passe à `cpu` |
| Jeu d'icônes | SF + Lucide (`SettingsPage.icon`) | SF + Lucide (`T3Icon`) | SF Symbols en simple. Lucide seulement là où la parité T3 l'exige, en avancé |
| Interrupteur | `T3SwitchStyle` maison (`T3SettingsView.swift:732`) | `Toggle` natif teinté (`MobileSettingsKit.swift:330`) | `Toggle` natif `.switch`, teinte = accent du thème, sur les deux |
| Bloc « Advanced » | `SAdvanced` replié (`SettingsComponents.swift:1370`), 3 fichiers | lien « Advanced » vers une sous-page (`MobileSettingsVoice.swift:83`, `MobileSettingsPages.swift:526`) | Supprimer les deux. Remplacer par `.advancedOnly()` sur chaque ligne |
| Carte d'accueil | Customize card Mac | carte compte capsule 58 pt + carte Customize | Carte compte seule, en tête, sur les deux |
| Rangées | hauteur 40, carte T3 (`SCardChrome`, `SettingsComponents.swift:556`) | `MSRowLayout` (`MobileSettingsKit.swift:215`), capsule sur l'accueil | Groupes à coins arrondis façon Réglages système : Mac 10 pt de rayon, lignes 36 pt mini ; iOS `List` insetGrouped natif. Mêmes séparateurs alignés sur le texte |
| En-tête de section | `SSection` titre 13 medium | `MSSection` titre majuscule | Titre de groupe en casse normale, `.secondary`, 13 pt Mac et 15 pt iOS (style natif) |
| Couleurs | `SettingsColors` (`SettingsComponents.swift:7`), `T3.hex(0x8B8B8B)` en dur | `T3M` (`MobileNativeRoot.swift:19`) | Couleurs sémantiques système (`.primary`, `.secondary`, `.tint`, `.red`) en simple. Plus de gris en dur |
| Surfaces | fond plat | fond plat `T3M.screen` | `fondationGlass` (`GlassSurface.swift:6`) pour barres, composer, bannières et feuilles. Contenu des réglages : fond système, pas de verre |
| Langue | Language dans General | Language dans General | identique, garder |
| Send shortcut / Return key | Chat > Send shortcut | Keyboard > Return key | une ligne « Send with » dans General |

---

## 6. Composants communs

Nouveaux composants partagés dans FondationKit, nouveau fichier `apple/Packages/FondationKit/Sources/FondationKit/FondationUI.swift` (API ci-dessous, figée ici pour que les autres lots codent contre elle).

```swift
public struct FEmptyState: View      // init(_ title: String, systemImage: String, message: String? = nil, action: (String, () -> Void)? = nil). Corps : ContentUnavailableView.
public struct FPill: View            // init(_ text: String, systemImage: String? = nil, tone: FTone = .neutral). Capsule, verre si macOS/iOS 26.
public enum   FTone                   // neutral, accent, success, warning, danger
public struct FInlineError: View     // init(_ message: String, detail: String? = nil, retry: (() -> Void)? = nil). Une ligne, détail dépliable.
public struct FSectionHeader: View   // init(_ title: String, footer: String? = nil)
public enum   FMetrics                // rowMinHeight, cornerRadius, hPadding, gap (valeurs Mac / iOS)
```

| Famille | Garder | Retirer ou remplacer |
|---|---|---|
| Rangée de réglage | Mac `SRow` (`SettingsComponents.swift:621`), `SStackRow` (:708). iOS `MSRowLayout` (`MobileSettingsKit.swift:215`), `MSLinkRow` (:368), `MSActionRow` (:396) | `SDetailsRow` (:1313) et `SDisclosureRow` (:1340) fusionnés dans `SStackRow` ; `MSIndexRow` (:703) remplacé par `MSLinkRow` |
| Interrupteur | `SSwitch` (:751) avec corps natif ; `MSSwitch` (`MobileSettingsKit.swift:330`) | `T3SwitchStyle` (`T3SettingsView.swift:732`) : plus utilisé en simple, supprimé quand plus aucun appel |
| Choix | `SPicker` (:832) en `Picker` natif menu ; `MSChoiceGroup` (:317), `MSChoicePage` (:455) | `SSegmented` (:456) gardé seulement pour 2 ou 3 options ; `SIntPicker` (:885) remplacé par `SPicker` ; `MSMenuRow` (`MobileSettingsPages.swift:336`) remplacé par `Picker` natif |
| En-tête de section | `SSection` (:496), `MSSection` (`MobileSettingsKit.swift:120`), stylés comme `FSectionHeader` | `MSHeader` (:95) si doublon |
| Bloc avancé | `.advancedOnly()` (autre agent) | `SAdvanced` (:1370) et les liens « Advanced » iOS |
| Pastilles | `FPill` | `SBadge` (:442), `SChip` (:1474), `ActivityPill` (`ActivityPages.swift:722`), `ActivityStateChip` (`ActivityListChrome.swift:113`), `ActivityLabelChip` (:76), `ForgeLabelChip` (`PullRequestDetailPage.swift:62`), `MobilePRLabelPill` (`MobilePRShared.swift:155`), `MobileIssueLabelPill` (`MobileMiscIssues.swift:92`) : corps délégués à `FPill`, noms gardés pour limiter le diff |
| État vide | `FEmptyState` | `AUEmptyState` (`ActivityPages.swift:610`), `ActivityEmptyState` (:776), `SidebarEmptyProjects` (`ShellViews.swift:953`), `AutomationEmptyRow` (`AutomationPage.swift:193`), `MobileEmptyThreadState` (`MobileChatUI.swift:142`), `MobileScreensEmptyState` (`MobileScreensTerminal.swift:696`), `MobileScreensSidebarListEmpty` (`MobileScreensIPad.swift:319`), `MobileThreadSearchEmptyState` (`MobileScreensThreadSearch.swift:81`) |
| Erreur en ligne | `FInlineError` ; `TimelineFailureRow` (FondationKit, inchangé) | `ExpandableErrorText` (`ExpandableErrorText.swift:7`) absorbé ; `MobileVoiceErrorPill` (`MobileComposerViews.swift:794`) |
| État de connexion | `StatusCapsule` (`StatusCapsule.swift:7`) | `ConnectionStatusPill` (`ConnectionStatusViews.swift:39`) si plus appelé |
| Bannières et toasts | composant de l'agent notifications | `ShellBanner` (`ShellViews.swift:23`), `ThreadBannerStack` (:144), `SidebarStatusBanner` (`SidebarAccountBar.swift:694`), `ProviderStatusBanner` (`ComposerTimelineExtras.swift:1044`), `MobileReconnectBanner`, `MobileErrorBanner` (`MobileBanners.swift:9`, :24), `ToastHost` (`Toasts.swift:97`). **Ne pas toucher ici** : migration par l'agent notifications |
| Boutons | `SButton` (:944), `SGhostButton` (:994) en styles natifs `.borderedProminent` / `.bordered` ; `MSActionRow` | `SSmallButton` (:1020), `SConfirmGhost` (:1181), `SConfirmSmall` (:1207) fusionnés dans `SConfirmButton` (:1541) |

### Lot 1 livré (2026-12-17)

API finale dans `FondationKit/FondationUI.swift` (résumé en tête du fichier) :

- `FMetrics` : `rowMinHeight` (Mac 36, iOS 44), `rowVPadding` (8, 11), `cornerRadius` (10, 19), `hPadding` (12, 16), `gap` (24, 20), `headerSize` (13, 15), `pillHeight` (18, 22), `headerSpacing` (6).
- `FTone` : `neutral`, `accent`, `success`, `warning`, `danger`. `.color` (couleur système) et `.style` (même chose, `.accent` suit la teinte `.tint(...)` du thème).
- `FPill(_ text, systemImage:, tone:)` et `View.fPillChrome(tone:, glass:)`. Écart assumé avec le plan : la pastille est un fond teinté, sans verre, car elle vit dans les lignes et listes (couche de contenu, où Apple n'utilise pas Liquid Glass ; le verre y rendait aussi le texte noir et cassait les captures). `glass: true` pour une pastille qui flotte au-dessus du contenu.
- `FEmptyState(_ title, systemImage:, message:, action:)` : `ContentUnavailableView`, action en `.bordered`.
- `FInlineError(_ message, detail:, retry:)` : une ligne, détail dépliable (chevron), bouton Retry optionnel.
- `FSectionHeader(_ title, footer:)`, avec `FSectionHeader.titleFont` et `.footerFont` réutilisés par `SSection`, `MSSection`, `MSHeader`.
- `View.fGroupBackground(fill:)` : groupe arrondi des lignes de réglages.
- `View.fondationGlass(_ shape, tint:, interactive:)` (GlassSurface.swift) : verre pour barres, bannières, capsules ; matériau avant 26. L'ancienne surcharge `fondationGlass(_:fallback:border:)` reste.
- `StatusCapsule` : verre via `fondationGlass`, `StatusCapsule.Tone.fTone`. `ConnectionStatusPill` (plus aucun appel) gardé, corps sur `StatusMark` + `fPillChrome`.

Côté apps (signatures inchangées) :
- Mac `SettingsComponents.swift` : `SSection` en groupe arrondi (`fGroupBackground`, sauf à plat) avec titre `FSectionHeader` ; `SRow` et `SStackRow` sur `FMetrics`. Corps natifs : `SSwitch` (`Toggle` `.switch`, petite taille, teinte accent), `SSegmented` (`Picker` segmenté), `SPicker` (`Picker` menu ; segmenté pour 2 ou 3 choix courts ; menu natif à sous-titres quand `details`, `icon` ou `dots`), `SButton` (`.bordered` / `.borderedProminent`, taille selon `height`), `SGhostButton` (`.borderless` petit). Fusions : `SSmallButton` = `SButton` petit ; `SConfirmGhost` et `SConfirmSmall` = `SConfirmButton(style: .ghost / .small)` ; `SDetailsRow` et `SDisclosureRow` = `SStackRow(collapsible: true, insetContent:)` ; `SBadge` = `FPill` ; `SChip` sur `fPillChrome`.
- iOS `MobileSettingsKit.swift` : `MSMetrics.hig` lit `FMetrics` ; `MSSection` et `MSHeader` titrés comme `FSectionHeader` ; `MSSwitch` en `.switch` explicite ; appui `MSPressStyle` en couleur sémantique.
- Restes pour les lots suivants : `T3SwitchStyle` (`T3SettingsView.swift`, lot 2) n'a plus d'appel et peut être supprimé ; `SDropdownLabel` reste utilisé hors de ce fichier (menus maison des lots 2 et 4) ; `MSIndexRow` reste (accueil iPad, lot 3) ; `SAdvanced` et `SScopeBar` inchangés (lot 2).

---

## 7. Lots de travail parallèles

Fichiers exclus de tous les lots :
- Bureau à distance : `crates/fondation-remote/src/desktop/*`, `SettingsRemoteDesktop.swift`, `DesktopConsentPanel.swift`, `MobileRemoteDesktop.swift`, `DesktopStream.swift`.
- Centre de notifications : `Toasts.swift`, `DeviceApprovalNotifier.swift`, `DeviceApprovalToasts.swift`, `ThreadNotifier.swift`, `ProviderUpdateToasts.swift`, `CloneToasts.swift`, `SettingsNotifications.swift`, `MobileNoticeCenter.swift`, `MobileSettingsNotifications.swift`, `MobilePush.swift`, `MobileBanners.swift`, `MobileScreensConnectionNotice.swift`, `MobileThreadConnectionStatus.swift`, et le fichier `UIMode` (FondationKit).
- `ShellViews.swift:10-426` (bannières) : zone réservée à l'agent notifications. Le reste du fichier appartient au lot 4.

Fichiers avec modifications non commitées au 2026-12-17 (autre agent, dictée) : `ComposerControls.swift`, `MobileComposerViews.swift`, `MobileThreadComposerControls.swift`, `MobileNativeRoot.swift`, `MobileShell.swift`. Les lots 5 et 6 attendent le commit de ces fichiers avant de les toucher.

Chaque lot : branche du checkout principal (pas de worktree), commits petits, build Mac et iOS verts, captures simple + avancé (clair et sombre), mise à jour des lignes concernées dans `docs-spec/parity/mac.tsv` et `ios.tsv` (note « advanced-only » quand une ligne passe en **A**, la preuve reste valable en mode avancé).

### Lot 1 : composants communs

Fichiers : `FondationUI.swift` (nouveau, FondationKit), `GlassSurface.swift`, `StatusCapsule.swift`, `ConnectionStatusViews.swift`, `apple/Apps/FondationMac/Sources/SettingsComponents.swift`, `apple/Apps/FondationMobile/Sources/MobileSettingsKit.swift`, tests FondationKit associés.
Travail : livrer l'API de la section 6 dans le **premier commit** (les lots 2 à 6 en dépendent). Corps natifs pour `SSwitch`, `SPicker`, `SButton`, `SGhostButton`. Métriques `FMetrics` appliquées à `SRow`, `SSection`, `MSRowLayout`, `MSSection`. Fusion des variantes de rangée et de bouton. Signatures publiques gardées pour ne casser aucun appel.

### Lot 2 : réglages Mac

Fichiers : `T3SettingsView.swift`, `SettingsView.swift`, `SettingsNavCards.swift`, `SettingsPagesGeneral.swift`, `SettingsPagesSystem.swift`, `SettingsPagesAgents.swift`, `AccountConnectSettingsPage.swift`, `SettingsProviders.swift`, `SettingsProviderEditors.swift`, `SettingsProviderAccountRow.swift`, `AddProviderSheet.swift`, `ProviderEnvVarRow.swift`, `SettingsPageTools.swift`, `MacConnectors.swift`, `SettingsMemory.swift`, `SettingsVoiceMicTest.swift`, `SettingsVoiceExtras.swift`, `SettingsReadAloud.swift`, `SettingsAccountVoiceExtras.swift`, `SettingsW3*.swift`, `W4Settings*.swift`, `SettingsBackgroundActivity.swift`, `SettingsAppearanceExtras.swift`, `SettingsAboutExtras.swift`, `SettingsEnvironmentsExtras.swift`, `EnvironmentLinkMap.swift`, `SettingsKeybindings.swift`, `KeybindingExtras.swift`, `SettingsSnapShots.swift`, `SettingsScheduledEditor.swift`, `SettingsBots.swift`, `SettingsDiagnostics.swift`, `SettingsTraceDiagnostics.swift`, `SettingsTelemetry.swift`, `SettingsT3Import.swift`, `SettingsProjectsExtras.swift`, `SettingsWidgets.swift`, `SettingsPrefs.swift`, `AccentPaletteCards.swift`, `MacThemePicker.swift`, `MacWorkingIndicatorPicker.swift`, `ThemeEditorSheet.swift`, `RestartResumeSetting.swift`, `MacSettingsSync.swift`.
Travail : `SettingsDestination` passe à 6 + 4 sections (section 3), groupes et ordre, icônes SF, renommages, `.advancedOnly()` ligne par ligne selon 3.3, interrupteur Advanced settings dans About, recherche qui signale les réglages avancés, suppression de `SAdvanced` aux 3 appels, fusions « Ask before deleting or archiving » et « Send with ». Garder les anciens slugs dans `SettingsDestination.from(slug:)`.

### Lot 3 : réglages iOS

Fichiers : `MobileSettingsHome.swift`, `MobileSettingsPages.swift`, `MobileSettingsCustomize.swift`, `MobileSettingsProviders.swift`, `MobileSettingsMemory.swift`, `MobileSettingsVoice.swift`, `MobileSettingsDictation.swift`, `MobileSettingsSpeechModels.swift`, `MobileSettingsReadAloud.swift`, `MobileSettingsGlobalVoice.swift`, `MobileSettingsSourceControl.swift`, `MobileSettingsSourceControlStates.swift`, `MobileSettingsTaskEditor.swift`, `MobileSettingsTaskDeliveries.swift`, `MobileSettingsEditors.swift`, `MobileSettingsEnvironmentDetail.swift`, `MobileSettingsEnvUpdate.swift`, `MobileSettingsDatabaseStorage.swift`, `MobileSettingsDiagnostics.swift`, `MobileSettingsManagedPolicy.swift`, `MobileSettingsOpenRouter.swift`, `MobileSettingsOverrides.swift`, `MobileSettingsSearchTerms.swift`, `MobileSettingsTargets.swift`, `MobileSettingsTestHooks.swift`, `MobileSettingsSwipeActions.swift`, `MobileConnectors.swift`, `MobileEnvironments.swift`, `MobileAccountScreens.swift`, `MobileThemePicker.swift`, `MobileWorkingIndicatorPicker.swift`, `MobileCustomWidgets.swift`, `MobileModelPickerPrefs.swift`.
Travail : même IA que le lot 2 (mêmes noms, ordre, icônes). Suppression des hubs et de la carte Customize. Accueil : carte compte + 6 lignes, puis séparateur « Advanced » + 4 lignes en mode avancé. `.advancedOnly()` selon 3.3. Sous-pages « Advanced » de Voice supprimées. Sign out remplace Log out. Usage accessible depuis Account.

### Lot 4 : coque et pages Mac

Fichiers : `FondationMacApp.swift`, `SidebarAccountBar.swift`, `SidebarConfirmations.swift`, `SidebarDropInject.swift`, `SidebarIsolation.swift`, `SidebarLimitRing.swift`, `SidebarProjectOrder.swift`, `SidebarRowLayout.swift`, `SidebarRowLayoutSheet.swift`, `ShellViews.swift` (hors 10-426), `ShellNoProject.swift`, `ShellMenu.swift`, `ShellCommands.swift`, `T3Chrome.swift`, `Palette.swift`, `WelcomeView.swift`, `FirstRunGate.swift`, `WelcomeConnectSection.swift`, `WordmarkHeroSnapshots.swift`, `AddProjectSheet.swift`, `ProjectIconPicker.swift`, `AutomationsSidebarSection.swift`, `BotsSidebarSection.swift`, `BotsMenuBar.swift`, `ActivityPages.swift`, `ActivityListChrome.swift`, `UsageExtras.swift`, `UsageLimitsSetup.swift`, `MacHealthPage.swift`, `AutomationPage.swift`.
Travail : sections 2.1, 2.2, 2.5 côté Mac. Pied de sidebar et menu compte simplifiés, entrées avancées masquées, actions de ligne réduites, accueil en 3 étapes, palette filtrée, adoption de `FEmptyState` et `FPill` dans ces fichiers.

### Lot 5 : coque et pages iOS

Fichiers : `MobileNativeRoot.swift`, `MobileNativeTabs.swift`, `MobileShell.swift`, `MobileChatsList.swift`, `MobileChatsOrganized.swift`, `MobileScreensIPad.swift`, `MobileScreensIPadInspectorThread.swift`, `MobileHome.swift`, `MobileMiscWelcome.swift`, `MobileWhatsNew.swift`, `MobileMiscCommandPalette.swift`, `MobileUsage.swift`, `MobileUsageRing.swift`, `MobileScreensUsageLimits.swift`, `MobilePRList.swift`, `MobileMiscIssues.swift`, `MobileScreensAddProject.swift`, `MobileScreensConnection.swift`, `MobileScreensThreadSearch.swift`, `MobileChatUI.swift`, `MobileThreadRowToggle.swift`, `MobileThreadGroups.swift`, `MobileMiscArchive.swift`, `MobileAutomations.swift`, `MobileBotsList.swift`.
Travail : sections 2.1, 2.2, 2.5 côté iOS. Onglets iPhone et iPad : Chats + Settings en simple. « PRs » devient « Pull requests ». Balayages réduits. Accueil en 3 étapes. Adoption de `FEmptyState` et `FPill`. Attendre le commit des fichiers modifiés (voir plus haut).

### Lot 6 : fil, composer, panneaux (Mac + iOS)

Fichiers Mac : `ComposerControls.swift`, `ComposerTriggers.swift`, `ComposerTimelineExtras.swift` (hors `ProviderStatusBanner` :1044), `ComposerDraftModel.swift`, `ComposerNewlineKey.swift`, `ModelPickerMinimal.swift`, `TimelineThreadHeader.swift`, `TimelineRowActions.swift`, `GitActionsT3.swift`, `ThreadLinkBadge.swift`, `PanelTabStrip.swift`, `PanelSurfaceLauncher.swift`, `PanelExtras.swift`, `BrowserLocalhost.swift`, `TimelineSubagentStatus.swift`, `UsageLimitRefill.swift`, `WorkflowLinks.swift`, `SubagentsPanel.swift`, `MacAttachmentTray.swift`, `ExpandableErrorText.swift`.
Fichiers iOS : `MobileComposerViews.swift`, `MobileComposerLogic.swift`, `MobileThreadComposerControls.swift`, `MobileThreadB1Composer.swift`, `MobileThreadB1NewTask.swift`, `MobileThreadAComposerNotices.swift`, `MobileThreadFeedControls.swift`, `MobileThreadGit.swift`, `MobilePanels.swift`, `MobileTurnActivity.swift`, `T3MobileChrome.swift`.
Travail : section 2.3 et 2.4. Filtre des surfaces avancées par `extension RightSurface { var isAdvanced: Bool }` posée dans `PanelSurfaceLauncher.swift` (l'enum reste dans `FondationMacApp.swift`, lot 4, non modifié ici). Renommages Changes et Preview. Composer réduit. « New chat ». `FInlineError` remplace `ExpandableErrorText` et `MobileVoiceErrorPill`.

### Ordre et contrôle

1. Lot 1, premier commit (API) : environ une heure. Les lots 2 à 6 démarrent en parallèle dès ce commit.
2. Lots 2 et 3 se relisent mutuellement en fin de course : captures côte à côte des 6 sections, mêmes libellés et même ordre.
3. Lots 4, 5, 6 : captures simple et avancé de chaque écran listé en section 1.3.
4. Fin : un passage de contrôle compare les deux registres de parité et vérifie qu'aucune ligne n'a perdu sa preuve en mode avancé.

---

## 8. Décisions à confirmer par Quentin

- **D1** : « chat » remplace « thread » dans toute l'UI visible (recommandé, iOS dit déjà « Chats » et « New chat »). Le code et les identifiants gardent `thread`.
- **D2** : « Computers » remplace « Remote control », « Environments » et « Machines ».
- **D3** : Terminal reste visible en mode simple (recommandé pour une app de code). Alternative : Changes, Files, Preview seulement.
- **D4** : la fusion « Ask before deleting or archiving » écrit deux préférences existantes. Si une seule est cochée en avancé, l'interrupteur simple s'affiche coché.

### Arbitrages retenus (2026-12-17)

- D1, D2, D3, D4 : recommandations retenues.
- Navigation simple, correction de 2.1 : sur iPhone, la barre d'onglets garde Chats, Pull requests et Usage en mode simple (demande explicite de Quentin, barre Liquid Glass standard). Sur Mac, Pull requests reste visible dans la barre latérale. Health et Bots restent visibles en simple (pages récentes demandées par Quentin). Issues, Workflows et Automations passent en avancé.
- Pas de commit dans les lots : Quentin commite lui-même. « Premier commit » du lot 1 signifie : lot 1 terminé avant le départ des lots 2 à 6.
- Fichiers non commités de `MobileShell.swift` et `MobileNativeRoot.swift` : modifications stables (dictée, barre d'onglets, correctif de crash). Les lots 5 et 6 peuvent les modifier mais doivent garder les `AnyView` (débordement de pile au lancement sur appareil sinon) et `MobileStandardTabBar`.
