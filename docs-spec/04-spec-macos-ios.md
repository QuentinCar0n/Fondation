# 04 — Spécification Clients Natifs Apple (macOS, iOS, iPadOS & watchOS)

Spécification complète des clients natifs Apple construits au-dessus de **`fondation-client-core`** (Rust via UniFFI), sans Electron, sans Chromium embarqué et sans React Native.

Direction visuelle validée : **ergonomie & structure T3 Code + sidebar gauche transparente native macOS (Liquid Glass / `NSVisualEffectView`) + feuille de contenu opaque arrondie + palette sobre Anthropic** ([mockup-t3.html](./mockup-t3.html) · [Sombre](./mockup-t3.png) · [Clair](./mockup-t3-light.png)).

---

## 1. Architecture Apple partagée (`FondationKit` Swift Package)

Un seul package Swift partage 80 % de la couche client entre **macOS**, **iOS**, **iPadOS** et **watchOS** :

```text
apple/
├── Packages/
│   ├── FondationClientCoreFFI/     # XCFramework généré par Cargo + UniFFI (macOS arm64, iOS arm64, sim)
│   └── FondationKit/               # Swift 6 (strict concurrency)
│       ├── State/              # @Observable stores alimentés par AsyncStream depuis Rust
│       ├── Theme/              # Tokens Sombre (#0D0D0C) / Warm Paper (#FAF9F5) / Terracotta (#D97757)
│       ├── Markdown/           # Rendu Markdown natif (swift-markdown + AttributedString + tree-sitter)
│       ├── DiffEngine/         # Modèle de hunks + commentaires inline + syntax tokens depuis Rust
│       ├── Terminal/           # Rendu grille VT haute fréquence (CoreText / Metal CALayer)
│       └── Speech/             # SFSpeechRecognizer on-device + AVSpeechSynthesizer (readAloud)
├── Apps/
│   ├── FondationMac/               # App macOS 26/27 (SwiftUI + AppKit bridges + fondationd embarqué)
│   ├── FondationMobile/            # App iOS & iPadOS (SwiftUI + UIKit bridges + Widgets + Live Activity + Share)
│   └── FondationWatch/             # Compagnon watchOS (approbations 1-tap + complications)
```

### Règles de performance Apple (budgets durs)
- **RAM Desktop au repos :** **< 80 Mo** (vs ~270 Mo Electron + GPU sur T3 Code).
- **Lancement à froid → premier frame utilisable :** **< 150 ms** sur Mac et iOS.
- **Premier commit instantané (leçon de `apps/mobile-nitro`) :** l'état en cache SQLite de `fondation-client-core` est chargé avant le premier `body` SwiftUI — jamais d'écran blanc ni de double construction au démarrage.
- **Scroll 120 fps (ProMotion) :** sur les longs threads (10 000+ messages) et gros diffs (40+ fichiers), utilisation de vues virtualisées à hauteur pré-calculée (`NSTableView` / `UICollectionView` wrappées si `LazyVStack` plafonne) + support natif des **gaps** (`detach`).
- **Zéro animation GPU permanente :** pas de `TimelineView` continu en arrière-plan ; indicateurs discrets pilotés par événements.
- **Accessibilité & i18n gratuits :** High Contrast, VoiceOver, Dynamic Type, RTL (arabe/hébreu) et navigation clavier gérés nativement par AppKit/UIKit/SwiftUI.

---

## 2. Spécification macOS (`FondationMac`)

### 2.1 Fenêtre, Sidebar transparente & Multi-fenêtres
- **Structure principale :** `NavigationSplitView` avec :
  - **Sidebar gauche transparente (248 px, redimensionnable) :** matériau natif macOS (`.ultraThinMaterial` / `NSVisualEffectView(material: .sidebar)` / `.glassEffect()` sur macOS Tahoe), bordure spéculaire subtile, traffic lights intégrés dans la barre de titre fusionnée (`.windowStyle(.hiddenTitleBar)` + `.windowToolbarStyle(.unifiedCompact)`).
  - **Feuille de contenu opaque arrondie (*inset sheet*, rayon 12 px, marge 7 px) :** fond `#0D0D0C` en sombre / `#FAF9F5` (*Warm Paper* Anthropic) en clair, hébergeant la colonne **Chat** et le panneau droit **Multi-surfaces**.
- **Pop-outs multi-fenêtres (parité `#51939`) :** `WindowGroup(id: "surface", for: SurfacePopout.self)` permet de détacher un Diff, un Fichier, un Terminal ou une Preview dans sa propre fenêtre macOS native.
- **Menu Bar Extra (optionnel) :** icône discrète dans la barre de menus affichant le nombre d'agents actifs, les approbations en attente et l'état du daemon `fondationd`.

### 2.2 Anatomie exacte des zones macOS

#### A. Sidebar gauche transparente (Style T3)
- En-tête : titre app + bouton bascule thème / réglages rapides.
- Barre de recherche rapide (`⌘K` ouvre la palette globale `tantivy`) + icônes *Nouveau projet* / *Nouveau thread* (`⌘N`).
- Projets avec **monogramme 2 lettres** (`FU`, `OS`, `RL`), liste de threads avec statuts discrets à droite (`Working` bleu, `✓ Done` vert, `11m` gris, badge ambre si approbation en attente).
- Sous-agents actifs affichés en retrait repliable sous leur thread parent.
- Pied de sidebar : tiroir `Settled` (`0 ›`) + 3 icônes (Réglages `⌘,`, Tâches planifiées, Usage/Quotas) + empreinte live `fondationd` (`11 Mo`).

#### B. Colonne centrale : Chat & Timeline
- **Topbar silencieuse (44 px) :** `[Monogramme] projet / Titre du thread` à gauche ; bouton d'ouverture de la **carte flottante Environment/Git** à droite.
- **Carte flottante Environment/Git (popover au clic ou épinglable) :** machine (`Mac Studio · fondationd 11 Mo`), `Open in Zed/Xcode/VS Code`, `+ Add project script`, branche/worktree (`feat/quic`), `Commit & push`, `Changes vs main (+142 -38)`.
- **Minimap verticale** à traits fins sur la gouttière gauche pour sauter entre les tours d'un long thread.
- **Flux de conversation :**
  - Prose éditoriale nette (`14 pt`, interligne `1.65`), blocs de code colorés par `tree-sitter` (zéro WebView), citations de fichiers cliquables (clic → ouvre dans le panneau droit ; clic droit → *Ouvrir dans le Diff* ou *Ouvrir dans l'éditeur*).
  - Bulles utilisateur sobres alignées à droite (`#1E1E1C` sombre / `#EFECE4` clair).
  - Séquence d'exécution sobre façon T3 (`Working for 16s` + ligne fine + lignes compactes cliquables : `Tasks 3/4`, `>_ Running cargo test ›`). Déplier une commande souscrit en direct au `CommandOutputHub`.
  - Cartes natives pour : **Approbation** (incluant sous-agents et **push hooks Git** avec digest), **Questions QCM** (`1–9` au clavier + réponse libre fermant bien la carte — résout `#54045`), **Plan (`proposed_plan`)**, **Demande de secret** (sélecteur Keychain/1Password), **Checkpoint** (`Diff` / `Revert`), **Visuels HTML** (`WKWebView` sandboxé léger).
- **Composer (bas) :**
  - Pile de messages en file (**Queue**, réordonnable/supprimable) affichée discrètement au-dessus si non vide ; mode **Steer** par défaut pendant un tour actif.
  - Prédiction fantôme acceptée via `Tab`.
  - Saisie multi-ligne avec menu `/` (commandes & skills), `@` (fichiers, symboles, terminaux, PR/Issues), drag & drop d'images/fichiers (stockés immédiatement en BLAKE3), **Stash** de brouillon.
  - Barre basse : trombone (pièces jointes) à gauche ; sélecteur **Provider / Modèle / Effort**, mode **Permissions** (`⌘⇧A`), bouton **Plan** (`⌘⇧P`), **Micro** (`SFSpeechRecognizer`, séparé du bouton Envoi — `#53995`), et bouton rond terracotta **Envoyer / Stop**.

#### C. Panneau droit Multi-surfaces (`⌘\`)
Barre d'onglets avec bouton **`+`** ouvrant le menu rapide des 7 surfaces (avec raccourcis lettre unique) :
1. **`Diff` (`D`) :** sélecteur de portée (*All / Last turn / Staged / Checkpoint*), mémorisé par thread ; liste des fichiers `+N -M`, filtre *Hide tests*, case *Viewed* ; diff unifié/split natif avec **commentaires inline envoyés à l'agent** ; Commit / Push / Créer PR.
2. **`Files` (`F`) :** arborescence projet/worktree, lecteur syntaxique `tree-sitter`, aperçu PDF natif (`PDFKit` avec pinch-to-zoom), images plein écran.
3. **`Terminal` (`T`) :** onglets PTY synchronisés avec `fondation-pty` (rendu CoreText/Metal 120 fps des lignes sales), `⌘F` recherche dans le buffer, bouton *Attacher la sortie au composer*.
4. **`Browser` (`B`, V2) :** `WKWebView` partagé automatisable par les agents (`preview_*`), barre d'annotations flottante, proxy SOCKS5 loopback local strictement vérifié par UID OS (jamais de fallback silencieux sur le `localhost` local).
5. **`Pull Request` (`P`) :** résumé PR, checks CI, logs CI, commentaires de review, guide de review IA, merge 1-clic.
6. **`Device` (`M`, V2) :** flux vidéo & contrôle du Simulateur iOS local ou via hôte Mac SSH.
7. **`Side chat` (`S`) :** thread secondaire côte à côte (ex. revue ou recherche en parallèle).

### 2.3 Cycle de vie du daemon `fondationd` sur macOS
- `FondationMac.app` embarque le binaire `fondationd` dans `Contents/Helpers/fondationd` (signé & notarisé).
- Au démarrage, l'app vérifie si un service `launchd` (`com.ultra.fondationd`) tourne déjà ; sinon elle lance le helper lié au cycle de vie de l'app (avec option en Réglages : *Garder `fondationd` actif en arrière-plan pour l'accès iPhone*).
- `IOPMAssertionCreateWithName` optionnel (`keepAwakeWhileAgentsWork`) pour éviter la mise en veille pendant qu'un agent travaille.
- Mises à jour via **Sparkle** (app macOS) + remplacement gracieux du daemon `fondationd` sans perdre les connexions (leçon de `07_server-updates.md`).

---

## 3. Spécification iOS & iPadOS (`FondationMobile`)

Construit en **SwiftUI + UIKit** 100 % natif (remplace à la fois `apps/mobile` et `apps/mobile-nitro`).

### 3.1 Navigation & Écrans clés
- **iPhone :** `NavigationStack` + barre d'onglets ultra-sobre (`Threads`, `Triage`, `PRs`, `Réglages`).
  - **Accueil orienté action :** en haut, cartes d'approbation en attente (glisser à droite = *Approuver*, glisser à gauche = *Refuser* ou *Répondre*) ; dessous, threads actifs groupés par machine/projet (vue **Flotte**).
  - **Écran Chat :** timeline fluide 120 fps, gestion native du clavier (`safeAreaInset`), composer compact avec dictée vocale Apple Speech on-device, pièces jointes photo/fichiers, sélecteur modèle/permissions en sheet native.
  - **Sheets inspecteur :** Diff lisible sur petit écran (retour à la ligne intelligent, commentaires inline), Terminal avec barre d'accessoires (flèches `↑ ↓ ← →`, `Tab`, `Ctrl`, `Esc` — résout `#16299`), Aperçu HTML/PDF natif (`WKWebView` / `PDFKit`).
- **iPadOS :** `NavigationSplitView` 2 ou 3 colonnes (sidebar transparente identique à macOS), raccourcis clavier matériels complets, support **scroll trackpad / molette sur le terminal** (résout `#53996`), validation explicite dans les sheets de réglages (résout `#53899`).

### 3.2 Intégrations profondes iOS
- **Appairage instantané :** scan QR code caméra → échange clé Ed25519 → découverte automatique LAN (Bonjour/mDNS), Tailscale, puis Relais E2EE. Les connexions survivent aux redémarrages iOS (stockage Keychain protégé `kSecAttrAccessibleAfterFirstUnlock` — résout `#53918`).
- **Réveil réseau zéro latence (`#30833`) :** sur `scenePhase == .active`, `fondation-client-core` sonde la socket existante et ouvre en parallèle une socket fraîche (ou migre QUIC) ; la première qui répond gagne. Les deep links reçus hors ligne sont mis en file et ouverts automatiquement dès la reconnexion (résout `#43661`).
- **Notifications push actionnables (APNs) :** catégorie `APPROVAL_REQUEST` avec boutons directs sur l'écran verrouillé (*Approuver* / *Refuser* / *Répondre*) déclenchant une requête RPC authentifiée en arrière-plan (`UNNotificationServiceExtension` / `BGTask`).
- **Live Activities & Dynamic Island (`ActivityKit`) :** affiche l'agent en cours, la durée écoulée et l'état (*Running / Waiting approval / Done*), avec recréation propre si l'utilisateur l'a balayée puis qu'une nouvelle approbation arrive (résout `#39900`).
- **Widgets (`WidgetKit`) :** statut de la flotte d'agents et compteur Triage sur l'écran d'accueil / verrouillé.
- **Share Extension :** partager un lien, une image, un log ou une capture d'écran directement dans un thread existant ou un nouveau thread.

---

## 4. Spécification watchOS (`FondationWatch`)

Extension légère de `FondationMobile` :
- **Notification interactive miroir / autonome :** titre du projet, commande résumée (ou digest hook Git), deux gros boutons tactiles (**Approuver** / **Refuser**) + dictée rapide pour refuser avec retour.
- **App Watch minimaliste :** liste des 5 threads actifs / en attente d'approbation + complication sur le cadran (*2 agents actifs · 1 approbation*).

---

## 5. Stratégie de Build, Tests & Vérification

1. **Pipeline Rust → Swift :** script unique `scripts/build-xcframework.sh` (compile `fondation-client-core` pour `aarch64-apple-darwin`, `aarch64-apple-ios`, `aarch64-apple-ios-sim` + génère les bindings Swift UniFFI).
2. **Tests déterministes bout en bout :**
   - `fondationd` lancé avec le provider `Replay` (zéro appel API payant).
   - **CI serveur :** `cargo test` + benchmarks RAM (`< 15 Mo` idle, `< 60 Mo` 10 threads), cold start (`< 50 ms`), wire RX+TX, soak 5 min sans fuite.
   - **CI Apple :** tests unitaires Swift (`FondationKitTests`), XCUITest macOS & iOS Simulator (vérification cold start `< 150 ms`, scroll 60 threads, switch thread, approbation, diff).
3. **Distribution :**
   - macOS : `.dmg` signé + notarisé Apple Developer ID + Homebrew Cask + Sparkle auto-update.
   - iOS / iPadOS / watchOS : TestFlight puis App Store.
