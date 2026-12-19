# Spécification Produit, Surfaces & Design UI (Codex × Anthropic)

Spécification complète de l'expérience utilisateur et des 4 surfaces clients (Desktop, Mobile, Web, CLI) reprenant l'ensemble fonctionnel de T3 Code (`apps/web`, `apps/desktop`, `apps/mobile`, `apps/mobile-nitro`, `docs/user/*`), avec :
- **Ergonomie & structure du chat inspirées d'OpenAI Codex** (centre de commande multi-agents, timeline structurée à nœuds riches compacts, panneau droit de diff/review avec commentaires inline, composer Steer/Queue + prédictions `Tab`).
- **Direction visuelle & palette de couleurs inspirées d'Anthropic / Claude** (surfaces papier chaudes / charbon chaud, accent terracotta, typographie éditoriale apaisée, contraste net et reposant sur de longues sessions).

### Direction UI retenue : T3 Code + Sidebar transparente macOS (Liquid Glass)
- **Direction retenue (`Fondation Ultra`)** : ergonomie et structure de **T3 Code** (monogrames projet, minimap verticale, carte flottante Environment/Git, étapes `Working for Xs`, panneau droit multi-surfaces `+ Browser / Terminal / Files / Diff / PR / Device / Side chat`), associée à une **sidebar gauche transparente native macOS** (`NavigationSplitView` / `.sidebar` / `NSVisualEffectView` Liquid Glass) encadrant un panneau de contenu opaque arrondi (*inset sheet*) aux teintes Anthropic (charbon profond `#0D0D0C` en sombre, papier chaud `#FAF9F5` en clair, terracotta `#D97757` chirurgicale sur l'action d'envoi).
  - Prototype interactif : [mockup-t3.html](./mockup-t3.html) · [Sombre PNG](./mockup-t3.png) · [Clair PNG](./mockup-t3-light.png)
- Références comparatives conservées :
  - Style Codex : [mockup-codex.html](./mockup-codex.html) · [PNG](./mockup-codex.png)
  - Style Claude Code : [mockup-claude.html](./mockup-claude.html) · [PNG](./mockup-claude.png)

### Principe directeur : Sobriété monochrome (mesurée sur les vraies apps)
- **Quasi-monochrome par défaut :** les vraies apps Codex (`#171716` / `#1E1D1C`), Claude Code (`#191918` / `#252524`) et T3 Code (`#000000` / `#060606`) n'utilisent presque aucune couleur vive dans le chrome ; la terracotta (`#D97757`) reste un accent chirurgical (anneau actif, avatar, ou bouton d'envoi unique).
- **Un seul en-tête silencieux par colonne :** titre + 2–3 icônes discrètes, aucun gros bouton coloré dans la barre du haut.
- **Étapes d'outils en texte nu :** simples lignes discrètes (`Explored`, `Ran …`, `Worked for 1m 18s ›`) sans boîtes ni badges superflus.

---

## 1. Système de Design : Palette Anthropic & Typographie

L'interface bannit les blancs cliniques (`#FFFFFF`) et les noirs bleutés froids au profit des neutres organiques chauds d'Anthropic, associés à la terracotta comme unique accent décisionnel.

### 1.1 Tokens de couleurs

| Rôle sémantique | Mode Clair (*Warm Paper*) | Mode Sombre (*Warm Charcoal*) | Usage |
| --- | --- | --- | --- |
| **Canvas principal (`--bg-canvas`)** | `#FAF9F5` | `#262624` | Fond principal de la timeline et du workspace |
| **Sidebar & Panneaux (`--bg-surface`)** | `#F4F3ED` | `#1F1E1D` | Barre latérale gauche, panneau droit |
| **Surface élevée / Composer (`--bg-elevated`)** | `#FFFFFF` | `#30302E` | Boîte du composer, cartes d'approbation, popovers |
| **Bulle utilisateur (`--bg-user-bubble`)** | `#EFECE4` | `#32312E` | Messages envoyés par l'utilisateur |
| **Bordure subtile (`--border-subtle`)** | `rgba(20,20,19,0.075)` | `rgba(255,255,255,0.075)` | Séparateurs fins de panneaux |
| **Bordure forte (`--border-strong`)** | `rgba(20,20,19,0.125)` | `rgba(255,255,255,0.12)` | Focus composer, boutons secondaires |
| **Texte principal (`--text-primary`)** | `#1A1918` | `#ECEBE4` | Corps du chat, titres, noms de threads |
| **Texte secondaire (`--text-secondary`)** | `#6B6257` | `#A69E93` | Métadonnées, chemins de fichiers, horodatages |
| **Texte tertiaire (`--text-muted`)** | `#9B9186` | `#6E685F` | Prédictions fantômes, placeholders, séparateurs |
| **Accent Terracotta (`--accent`)** | `#D97757` | `#D97757` | Bouton envoyer, onglet actif, agent actif, focus |
| **Accent Hover / Press (`--accent-strong`)** | `#C15F3C` | `#E38A6C` | États survol/actif, liens prioritaires |
| **Surface Accent (`--accent-soft`)** | `#F6E7DF` | `#33211A` | Fond de sélection active, badge `/plan`, puces actives |
| **Succès / Diff Ajout (`--diff-add`)** | `#2F6F4E` (fond `#E8F3EC`) | `#6BBF8E` (fond `#1A2B22`) | Lignes ajoutées, checks CI verts, état prêt |
| **Danger / Diff Suppr (`--diff-del`)** | `#B84233` (fond `#FBECE9`) | `#E07A6B` (fond `#331D1A`) | Lignes supprimées, refus, erreurs critiques |
| **Attention / Approbation (`--warn`)** | `#B87B24` (fond `#FBF3E4`) | `#E0A44D` (fond `#302618`) | Approbation en attente, quota bas, alerte hôte |

### 1.2 Typographie & Discipline graphique
- **Titres / Hero vide :** Serif éditoriale chaude (`New York` / `Iowan Old Style` / `Georgia`) — un clin d'œil discret à Claude sur l'écran d'accueil et les titres de plans.
- **UI & Corps de conversation :** Sans-serif système (`SF Pro Text` sur Apple, `Inter` sur Web/Linux), interligne aéré (`1.55`), largeur de lecture confortable (`max-width: 760px` centré dans la zone chat).
- **Code, Diffs, Branches, Commandes :** Monospace nette (`SF Mono` / `JetBrains Mono`) avec ligatures optionnelles et numéros de ligne alignés à droite (`tabular-nums`).
- **Zéro animation GPU permanente :** conformément aux invariants de T3 Code (`10_web-ui.md`), aucune animation CSS infinie lourde ne tourne en arrière-plan ; les transitions d'état sont courtes (`120–160 ms`, ease-out) et les indicateurs actifs utilisent des mises à jour légères sans repaint global.

---

## 2. Anatomie de l'Interface Desktop (Inspiration Codex)

Disposition en **3 colonnes redimensionnables** + barre d'état discrète, entièrement pilotable au clavier :

```text
┌───────────────────┬───────────────────────────────────────┬───────────────────────────────┐
│ SIDEBAR (256px)   │ CHAT & TIMELINE (Flex)                │ INSPECTEUR DROIT (420px)      │
│                   │ ┌───────────────────────────────────┐ │ [Diff 6] [Files] [Term] [Web] │
│ [+ Nouveau thread]│ │ Projet / worktree · branche +142-38│ │ ┌───────────────────────────┐ │
│ [⌘K Recherche]    │ │ Sandbox badge · [Commit/PR] [IDE] │ │ │ Filtre: All / Last turn   │ │
│                   │ └───────────────────────────────────┘ │ │ ▸ src/orchestrator.rs     │ │
│ Vues rapides      │                                       │ │   @@ -42,6 +42,14 @@      │ │
│ • Triage (2)      │   ┌─ Bulle utilisateur (chaude) ───┐  │ │   - old line              │ │
│ • Flotte / Crons  │   │ Prompt + @chips contexte       │  │ │   + new line              │ │
│ • Pull Requests   │   └────────────────────────────────┘  │ │   💬 Commentaire inline   │ │
│                   │                                       │ │      → envoyer à l'agent  │ │
│ Environnements    │   ▸ Worked for 18s · 4 reads · 2 cmds │ │ └───────────────────────────┘ │
│ ▾ Mac Studio      │   ▸ Thinking (replié fin de tour)     │ │                               │
│   ▾ fondation-ultra    │                                       │ │ [Commit & Push] [Créer PR]  │
│     ● feat/quic   │   Réponse markdown + citations        │ └───────────────────────────────┤
│     ▲ fix/pty (1) │   ┌─ Carte Approbation (terracotta)┐  │                               │
│     ✓ chore/docs  │   │ [Subagent] git push origin...  │  │                               │
│ ▾ VPS Hetzner     │   │ [Approuver] [Session] [Refuser]│  │                               │
│   ▾ api-prod      │   └────────────────────────────────┘  │                               │
│                   │                                       │                               │
│ ───────────────── │ ┌───────────────────────────────────┐ │                               │
│ RAM 11 Mo · Quota │ │ Queue: [1] Run cargo bench        │ │                               │
│ ⚙ Réglages        │ │ Steer ou message... (Tab: ghost)  │ │                               │
│                   │ │ [Claude Opus ▾] [Auto ▾] [/plan] ↵│ │                               │
│                   │ └───────────────────────────────────┘ │                               │
└───────────────────┴───────────────────────────────────────┴───────────────────────────────┘
```

### 2.1 Barre latérale gauche — Centre de commande multi-agents
- **Hiérarchie Environnement → Projet → Worktree / Thread :** reflète l'isolation réelle par worktree (inspiration Codex) et la nature multi-machines de T3 Code (Mac local + VPS + machines Tailscale).
- **Statuts en un coup d'œil :**
  - Point **terracotta** : agent en train de travailler (`running`).
  - Triangle **ambre** : approbation, question ou secret en attente (`waiting_input`), avec compteur.
  - Coche **sauge** : tour terminé, diff prêt à relire (`ready_for_review`).
  - Icône discrète **grise** : settled / archivé (masqué par défaut, accessible via le tiroir Archives ou `⌘K`).
- **Sous-agents imbriqués :** visibles en arbre repliable sous leur thread parent, sans polluer la liste principale quand ils sont inactifs.
- **Vues transverses :**
  - **Triage / Inbox :** tous les threads de toutes les machines qui attendent une action humaine.
  - **Vue Flotte :** grille temps réel de tous les agents actifs sur tous les environnements.
  - **Pull Requests & Issues :** vue consolidée (GitHub, GitLab, Linear, Jira) avec lien direct vers les threads associés.
  - **Workflows & Tâches planifiées :** gestion des crons, webhooks et runs multi-étapes.
- **Pied de sidebar sobre :** alerte de pression CPU/RAM hôte (si seuil dépassé), consommation `fondationd`, mise à jour serveur/providers en une capsule (`Update everything`), réglages.

### 2.2 Timeline de conversation — Nœuds riches façon Codex
- **Regroupement intelligent des étapes d'outils (« Work Log ») :**
  - Pendant l'exécution, l'étape courante s'affiche en ligne sobre avec chrono en direct (`Reading server.rs…`).
  - Une fois la séquence terminée, elle se compacte en un tiroir propre d'une ligne : **`Worked for 18s · 4 files read · 2 commands · 3 edits`**.
  - **Correction explicite d'un défaut connu de Codex :** le repliement réduit réellement la hauteur du nœud à une seule ligne (zéro espace blanc fantôme, zéro saut de scroll).
- **Blocs Reasoning / Thinking :** ouverts en typographie atténuée pendant le tour actif, repliés automatiquement dès que la réponse finale arrive (un clic pour inspecter).
- **Streaming de commande à la demande :** déplier une ligne de commande souscrit en direct au `CommandOutputHub` (zéro charge mémoire/réseau tant que la carte reste fermée).
- **Cartes d'interaction structurées :**
  - **Approbation d'action** (commande, édition, push hooks Git avec digest affiché, ou demande remontée d'un sous-agent).
  - **Question structurée (`user_input_request`)** avec choix rapides au clavier (`1–9`) et champ libre.
  - **Demande de secret (`secret_request`)** masquée + sélecteur 1Password/Keychain si l'utilisateur a `providers:manage`.
  - **Carte de Plan (`proposed_plan`)** : titre serif, étapes numérotées, boutons « Approuver & exécuter », « Éditer le plan », « Exécuter avec un autre modèle ».
  - **Checkpoints inline** : jalon discret en fin de tour (`Checkpoint #4 · +48 -12`) permettant d'ouvrir le diff du tour ou de rembobiner workspace + conversation.
  - **Rendu HTML / Graphiques / Médias** : graphiques et maquettes HTML sandboxés inline + visionneuse d'images plein écran.
- **Virtualisation & Gaps :** scroll fluide à **120 fps** sur 10 000+ messages ; saut direct vers un résultat de recherche via fenêtre détachée avec indicateur cliquable « Charger X messages masqués ».

### 2.3 Composer — Pilotage en temps réel façon Codex
- **Double mode Steer / Queue pendant l'exécution :**
  - Saisir et presser `Entrée` pendant un tour actif envoie un **Steer** (réoriente l'agent immédiatement sans tout casser), ou bascule en **Queue** (`⇧Entrée` ou mode par défaut configurable) pour empiler les instructions suivantes.
  - Les messages en file apparaissent dans une **pile éditable et réordonnable** juste au-dessus du composer.
- **Prédictions de prompt fantômes (`Tab`) :** à la fin d'un tour, une suite probable s'affiche en texte fantôme (`--text-muted`) ; `Tab` l'accepte dans le composer pour relecture/envoi rapide.
- **Menu `/` (Slash commands) & `@` (Contexte) :**
  - `/` : `/plan`, `/goal`, `/review`, `/compact`, `/handoff`, `/worktree`, `/branch`, `/clear`, skills du provider.
  - `@` : fichiers du workspace, symboles, extraits de terminal, PR/Issue, capture d'écran ou élément DOM de la Preview.
- **Brouillons & Stash :** brouillon persisté par thread + menu **Stash** pour mettre de côté un prompt long sans le perdre.
- **Barre de contrôles basse :**
  - Sélecteur **Provider / Instance + Modèle + Effort** (changement à chaud en plein thread avec handoff automatique si changement de provider).
  - Sélecteur **Permissions** (`Supervised`, `Auto-accept edits`, `Auto`, `Full access`, raccourci `⌘⇧A`) avec badge sandbox clair.
  - Bouton **Plan**, **Pièces jointes** (drag & drop / collage images), **Dictée vocale** (`Apple Speech`), **Quota live** (jauge discrète), **Envoyer / Stop**.

### 2.4 Panneau droit — Inspecteur multi-surfaces
S'ouvre/se ferme instantanément (`⌘\`), mémorisé par thread :
1. **Diff & Review (Codex-style) :**
   - Sélecteur de portée : *Tous les changements*, *Dernier tour*, *Staged / Unstaged*, *Par checkpoint*, *PR Stack*.
   - Arbre de fichiers avec stats `+N -M`, filtre « Masquer les tests », case « Vu ».
   - **Commentaires inline sur n'importe quelle ligne ou plage du diff** : regroupe plusieurs annotations puis envoie tout d'un coup à l'agent (« Fix 3 review comments »).
   - Actions Git en un clic : **Commit**, **Push**, **Créer / Ouvrir PR**, **Générer guide de review**.
2. **Fichiers :** arborescence projet/worktree, prévisualisation avec coloration syntaxique, recherche dans les fichiers (`⌘⇧F`), ouverture rapide dans l'éditeur externe.
3. **Terminal :** onglets PTY synchronisés avec le serveur (rendu grille VT ultra-léger), bouton « Attacher la sortie au prompt ».
4. **Preview Web :** navigateur intégré partagé avec l'agent (mode inspection d'éléments DOM, screenshots, tunnel SOCKS5 loopback transparent pour environnements distants).
5. **Devices :** vue temps réel iOS Simulator / Android Emulator (local ou Mac SSH distant) avec contrôle tactile et captures.

---

## 3. Spécification des autres Surfaces Clients

### 3.1 Application Mobile (iOS / Android) & Apple Watch
S'appuie sur le même cœur Rust (`fondation-client-core` via UniFFI) et une UI 100 % native (SwiftUI sur iOS / Jetpack Compose sur Android), en évitant la surcharge de React Native tout en reprenant les bonnes pratiques de `apps/mobile-nitro` :
- **Premier écran au premier commit :** l'état en cache s'affiche instantanément au lancement sans écran blanc ni double rendu.
- **Écran d'accueil orienté action :** bannière « En attente d'approbation » en haut, puis threads regroupés par environnement/projet.
- **Approbation en un geste :** swipe rapide ou notification interactive (iOS Lock Screen & **Apple Watch**) pour approuver/refuser une commande en 1 seconde sans déverrouiller le Mac.
- **Navigation fluide :** chat complet + composer vocal natif + panneau Diff/PR mobile lisible + terminal lecture/interaction + capture/partage (iOS Share Extension & Widgets d'écran d'accueil).
- **Réveil réseau robuste :** au retour au premier plan, probe de la socket existante + course de reconnexion parallèle (pas d'attente de timeout silencieux iOS/Android) et migration vers QUIC à terme.

### 3.2 Client Web (`Fondation Web`)
- **Cœur WASM (`fondation-client-core`) + front léger** (Solid/Svelte ou HTML/TS minimal sans lourdes dépendances comme pdf.js/sql.js chargées au démarrage).
- **Zéro proxy serveur :** le catalogue d'environnements vit dans le navigateur ; les URLs d'appairage placent le secret dans le fragment `#` (jamais envoyé au serveur hébergeant l'app web) puis le purgent de l'historique.
- **Double mode :** servi localement par `fondationd` (`fondation up`) ou hébergé en statique pour l'accès distant.

### 3.3 Interface CLI (`fondation`)
Binaire unique embarquant serveur + client CLI :
- `fondation up [--share]` : démarre `fondationd`, ouvre le client ou affiche QR code / URL d'appairage.
- `fondation pair` / `fondation auth` : gestion des appairages, scopes et sessions actives.
- `fondation connect` : liaison au relais distant / Tailscale / SSH.
- `fondation service install|start|stop|status` : gestion du daemon en tâche de fond (launchd / systemd).
- `fondation thread` / `fondation project` / `fondation workflow` / `fondation triage` : pilotage scriptable en ligne de commande.
- `fondation doctor` / `fondation trace` / `fondation update` : diagnostic, export de traces et mise à jour sécurisée.

---

## 4. Raccourcis clavier & Règles d'ergonomie (« Hit every surface »)

- **Points d'entrée cohérents :** toute action importante existe dans l'UI, la palette de commandes (`⌘K`) et les raccourcis configurables (`server.upsertKeybinding`).
- **Zéro porte à sens unique (*Reverse states*) :** toute action réversible (snooze, archive, settle, unlink, masquer un panneau, cacher un fichier) a un chemin de retour visible et immédiat.
- **Raccourcis par défaut clés :**
  - `⌘K` : Palette de commandes & recherche plein texte globale (`tantivy`)
  - `⌘N` : Nouveau thread (dans le projet/worktree courant)
  - `⌘⇧A` : Changer le mode de permissions du thread
  - `⌘⇧P` : Basculer le mode Plan
  - `⌘\` : Ouvrir / fermer l'inspecteur droit (Diff / Files / Term / Preview / Device)
  - `⌘J` : Ouvrir / fermer le tiroir Terminal
  - `Tab` : Accepter la prédiction de prompt fantôme
  - `Esc` : Arrêter le tour actif (avec garde-fou si en cours) ou fermer le menu actif
- **Internationalisation (i18n) :** textes externalisés dès le départ (FR / EN au minimum) sur toutes les surfaces.
