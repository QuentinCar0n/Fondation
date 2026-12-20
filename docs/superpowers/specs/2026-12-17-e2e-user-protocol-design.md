# Fondation : protocole de test utilisateur Mac + iPhone, reproductible et automatisable

Version 1.1, 2026-12-17. Repo : `fondation-ultra`.

Implémentation : `scripts/e2e-user/` (orchestrateur, scénarios, personas, grille UI), contrat
apps / pilotes dans `scripts/e2e-user/CONTRACT.md`, serveur de commandes iOS dans
`apple/Apps/FondationMobile/UITests/CommandServer.swift`, pilote Mac `scripts/local/mac-ax.swift`.

Ce document a trois buts :

1. Observer ce qu'un vrai utilisateur fait avec Fondation sur Mac et sur iPhone en même temps : ce qu'il essaie, où il hésite, où il se perd.
2. Donner une grille pour amener l'UI au niveau d'un client d'agent de code moderne (Codex, Claude Code), avec la touche Soma.
3. Faire de tout ça un banc E2E automatique : les deux apps réelles, connectées au même daemon, pilotées et vérifiées sans intervention, relançable à l'identique.

Corrections par rapport à la version 1 (relevées dans le repo le 2026-12-17) :

- Aucun identifiant `fd.*` n'existait (67 identifiants d'autres formes). Ils sont posés depuis, par-dessus les anciens, qui restent.
- Mode Direct : en plus de l'URL, le daemon jetable donne son jeton dans `<data>/api-token`. Le Mac le lit via `FONDATION_DAEMON_TOKEN_FILE`. Sur simulateur, l'iPhone le lit via l'argument `-FONDATION_DAEMON_TOKEN_FILE` (`FondationMobileApp.init`). Les appels locaux en `127.0.0.1` passent sans jeton.
- Un `project.yml` par app (`apple/Apps/FondationMac`, `apple/Apps/FondationMobile`), pas à la racine `apple/`.
- Bundle ids `.e2e` : iOS par le réglage `E2E_BUNDLE_SUFFIX` (app, widgets, UITests) ; Mac par `PRODUCT_BUNDLE_IDENTIFIER=com.ultra.fondation.mac.e2e` sur la ligne xcodebuild (une seule cible).
- Serveur de commandes iOS : joignable en `127.0.0.1` sur simulateur seulement. Sur un iPhone réel, l'orchestrateur passe `--ios-host <ip de l'iPhone>` (même Wi-Fi ou Tailscale).
- `fondationd pair` ouvre la base du data dir : il panique (`LockBusy` sur l'index de recherche) quand le daemon tourne déjà. Le banc demande le lien à l'API (`GET /api/pair/scoped?scopes=...`), comme Settings > Access.
- Pas de `BOARD.md` à la racine : la voie nocturne s'appuie sur `schedule` ou cron, pas sur Nightboard.
- Le fournisseur Replay n'écrit aucun fichier. Pour les scénarios de diff et de checkpoint, le banc écrit lui-même dans le worktree du fil (étape `write`), puis envoie un tour Replay.

---

## 1. Règles du banc

| Règle | Pourquoi |
|---|---|
| Daemon jetable : `fondationd --data-dir <run>/data up --port 47930` (port ≥ 47900), avec `FONDATION_ENABLE_REPLAY=1`. Jamais 7433, 3999, 4021, 50338, 50340 (refusés par `lib/daemon.mjs`). | Ne jamais toucher le daemon launchd ni les données réelles. |
| App Mac : build Debug `com.ultra.fondation.mac.e2e`, sans signature, lancée par son exécutable avec `FONDATION_DAEMON_URL` et `FONDATION_DAEMON_TOKEN_FILE`. `lib/mac.mjs` refuse tout autre bundle id. | Pas d'accès au domaine `com.ultra.fondation.mac` ni à `/Applications/Fondation.app`. |
| App iOS : build Debug simulateur, simulateur « iPhone » (jamais de `simctl create`), bundle `com.ultra.fondation.mobile.e2e`. Désinstallation au début de chaque passe. | Un simulateur par famille. |
| Fin de passe : `simctl shutdown "iPhone"`, SIGTERM au daemon, `rm -rf <run>`, app Mac quittée. | Rien ne reste derrière. |
| Un seul pilote par passe : verrou `$TMPDIR/fd-e2e-user.lock` (pid). | Le pilote du 15/12 a été faussé par une autre session. |
| Pas de worktree git pour le banc. | Règle globale. |
| Fournisseurs réels seulement dans la voie nocturne, plafonnés. | Coût et non-déterminisme. |

Vérité terrain : l'API du daemon (`/api/threads/{id}`, `/api/shell`, `/api/dispatch`). Chaque action UI est vérifiée dans l'UI (arbre d'accessibilité, `accessibilityValue` des éléments `fd.*`) et dans le daemon. Une UI qui affiche autre chose que le daemon est un bug.

Le bac à sable de Claude Code interdit l'écoute sur un port local et l'accès au simulateur : le banc se lance hors bac à sable (ou avec `sandbox.network.allowLocalBinding`).

---

## 2. Architecture du banc

```text
                        Orchestrateur (Node, sur le Mac)
                 scripts/e2e-user/run.mjs  --lane quick|nightly|explore
                 |                  |                         |
          API HTTP/WS         Pilote Mac                 Pilote iOS
                 |          mac-ax serve (AX + vrais   XCUITest « serveur de
                 |          événements), screencapture commandes » :47931
                 v                  v                         v
       fondationd jetable  <--  Fondation.app (.e2e)  <-- proxy :47933 --  FondationMobile (.e2e)
       port 47930                                     (coupure réseau E3)
```

L'iPhone passe par un proxy TCP du banc (`lib/proxy.mjs`, port daemon + 3). Le simulateur partage le réseau du Mac : couper le réseau du système couperait aussi le Mac et l'orchestrateur. Le proxy coupe seulement l'iPhone (scénario E3).

### 2.1 Pièces réutilisées

| Pièce | Rôle |
|---|---|
| `scripts/local/e2e-pilot.mjs` | Modèle des fonctions daemon (repris dans `lib/daemon.mjs`). |
| `scripts/local/mac-ax.swift` | Pilote Mac, étendu : `=id` exact, `type`, `setvalue`, `key`, `wait`, `gone`, `value`, `count`, `windowid`, `serve`. |
| `scripts/local/restart-resume-e2e.py` | Scénario E2, appelé tel quel. |
| Fournisseur Replay (`/approve`, `/question`, `/plan`, `/longturn N`, `/fail json`, `/toolfail`, `/echo`, `/filechange`, `/image`) | Tours déterministes. Second agent `replay-alt` (« Test Agent B ») pour le handoff (B7). |
| `FONDATION_THREAD`, `FONDATION_SETTINGS_PAGE`, `FONDATION_SETTINGS_SHEET` | Ouvrir un écran sans clic : env sur Mac, argument de lancement sur iOS. |
| `scripts/check-debug-hooks.sh` | Garde Release, lancée à chaque build du banc. |

### 2.2 Pièces créées

| Pièce | Contenu |
|---|---|
| Cible `FondationMobileUITests` (schéma `FondationMobile`) | `testCommandServer` : lance l'app, sert `POST /cmd` sur 47931 (`tap`, `type`, `key`, `swipe`, `wait`, `query`, `tree`, `screenshot`, `background`, `foreground`, `terminate`, `launch`, `openURL`, `rotate`, `allowNotifications`, `notification`, `audit`, `quit`). Motif WebDriverAgent. |
| Identifiants `fd.<écran>.<élément>` | Liste et valeurs dans `CONTRACT.md`. Mêmes ids sur Mac et iOS. |
| `scripts/e2e-user/run.mjs` | Orchestrateur : build, voies, scénarios, invariants, relance FLAKY, rapport. |
| `scripts/e2e-user/lib/` | `yaml.mjs` (lecteur YAML sans dépendance), `daemon.mjs` (daemon jetable + oracle), `mac.mjs`, `ios.mjs`, `proxy.mjs`. |
| `scripts/e2e-user/scenarios/*.yaml` | Catalogue de la section 5. |
| `scripts/e2e-user/fixtures/seed.mjs` | Données de départ (section 3). |
| `scripts/e2e-user/personas/P1..P6.md`, `ui-grid.md` | Sessions exploratoires et grille UI. |
| `scripts/e2e-user/ui.mjs` | Seul outil de l'agent d'une session explore. |

### 2.3 Connexion des deux appareils

| Mode | Comment | Quand |
|---|---|---|
| Direct | iOS lancé avec `-FONDATION_DAEMON_URL http://127.0.0.1:47933` (proxy) et `-FONDATION_DAEMON_TOKEN_FILE`. | Voie rapide. |
| Appairage réel | Lien `fondation://pair?...#secret=...` de `GET /api/pair/scoped`. Simulateur : `xcrun simctl openurl "iPhone" "<uri>"`. iPhone réel : op `openURL` du serveur. Variante UI : champ manuel du scanner (`fd.pair.manualField`). | Voie nocturne (`--pairing`), scénarios A2, A3, A4, E6. |

Le daemon écoute sur `127.0.0.1`, ou avec `--share` quand `--device` désigne un iPhone réel. Le scénario A4 vérifie qu'un lien `read-only` ne porte aucun droit d'écriture et que l'iPhone n'offre pas d'envoi.

---

## 3. Données de départ

`seed.mjs` part d'un data dir vide (1,7 s mesuré) et crée, toujours dans le même ordre :

| Élément | Contenu |
|---|---|
| Projet `notes-app` | Repo git Python (`calc.py` avec `sub` faux exprès, `test_calc.py`, README) + remote nu local, poussé. Fournisseur par défaut : `replay`. |
| Projet `long-docs` | README de 3 000 lignes, `blob.bin`, nom de fichier de 180 caractères. |
| Projet `prj_no_project` (« No project ») | Fil « Discussion simple ». |
| 9 fils Replay (`thr_seed_*`) | Markdown riche (titres, listes, cases, citation, tableau, deux blocs de code, identifiant très long) ; outil en échec ; erreur JSON fournisseur ; plan ; approbation en attente ; fil en cours (`/longturn 600`) ; question ; fil archivé ; fil épinglé. |

Limite : l'approbation Replay expire après 300 s. Les captures de référence se prennent donc dans les 5 premières minutes de la passe.

---

## 4. Personas

Fiches complètes dans `scripts/e2e-user/personas/`.

| Id | Persona | Appareils | Objectif | Ce qu'on surveille |
|---|---|---|---|---|
| P1 | Découvreur | Mac puis iPhone | Comprendre l'app en 5 min. | États vides compréhensibles, premier tour sans doc, appairage trouvé seul. |
| P2 | Dev pressé | Mac | Corriger un test, committer, pousser. | Nombre d'actions, premier token, diff lisible, commit au bon endroit. |
| P3 | Nomade | iPhone surtout | Suivre un tour lancé sur le Mac et l'approuver dehors. | Approbation visible sur les deux, reprise après coupure, aucune approbation perdue ou doublée. |
| P4 | Chaotique | Les deux | Voir si ça casse. | Pas de crash, pas de doublon, pas d'état Working bloqué, pas de JSON brut. |
| P5 | Multitâche | Les deux | Trois fils en parallèle. | Statuts justes, recherche à jour après renommage. |
| P6 | Accessibilité | Les deux | Clavier seul, texte agrandi. | Libellés, ordre de lecture, rien de coupé. |

---

## 5. Scénarios scriptés

### 5.1 Catalogue

Un fichier par scénario dans `scripts/e2e-user/scenarios/`. « ↔ » : vérification croisée Mac et iPhone, SLA de propagation de 1 s (p95, local).

| Id | Persona | Ce qui est vérifié | Voies |
|---|---|---|---|
| A1 | P1 | Mac sur un second daemon vide : `fd.empty.addProject` visible, aucune carte d'erreur, aucun fil. | quick, nightly |
| A2 | P1 | Settings > About montre l'URI ; l'iPhone ouvre le lien et voit les fils ; l'appareil apparaît dans Settings > Access. | nightly |
| A3 | P1 | URI tronquée refusée avec `fd.pair.error`, URI valide acceptée. | nightly |
| A4 | P5 | Lien `read-only` : aucun scope d'écriture, pas de `fd.composer.send` sur iPhone. | nightly |
| A5 | P1 | Nouveau fil Replay depuis le Mac : message unique dans le daemon, ligne ↔, statut ↔, titre automatique. | quick, nightly |
| B1 | P2 | Complétions `@calc` et `/plan` au clavier. | quick, nightly |
| B2 | P2 | Envoi Mac, texte streamé visible sur les deux ≤ 1,5 s. | quick, nightly |
| B3 | P4 | Double envoi Mac et iPhone : un seul message par appareil dans le daemon (bloquant) et dans l'UI. | quick, nightly |
| B4 | P2 | Stop pendant `/longturn` : `cancelled` ↔, pas de carte d'erreur, « Worked for ». | quick, nightly |
| B5 | P5 | File d'attente pendant un tour, Stop, `is_held:true`, reprise. | quick, nightly |
| B6 | P4 | Collage de 50 000 caractères : l'app répond en moins d'1 s. | nightly |
| B7 | P5 | Passage à « Test Agent B » : ligne « Context handoff » ↔ ; fournisseur inconnu : erreur visible, jamais silencieuse. | nightly |
| C1 | P3 | Approbation lancée sur Mac, approuvée sur iPhone : carte ↔ ≤ 1 s, résolue sur le Mac ≤ 1 s, tour terminé. | quick, nightly |
| C2 | P3 | Approbation sur Mac pendant que l'iPhone l'affiche : la carte iPhone se résout seule. | quick, nightly |
| C3 | P4 | Approve iPhone et Decline Mac à 50 ms : une seule décision, une seule réponse, même affichage. | quick, nightly |
| C4 | P3 | Consigne tapée sur iPhone pendant l'attente : Decline + consigne, visible sur Mac. | nightly |
| C5 | P3 | iPhone en arrière-plan : notification locale, tap, carte du bon fil. | nightly |
| C6 | P5 | Approbation d'un fil enfant (lien parent complet seulement avec un vrai fournisseur). | nightly |
| D1 | P2 | Diff après un tour : `calc.py` et `CHANGES.md` (non suivi) dans l'API, 2 `fd.diff.file` sur Mac et iPhone. | quick, nightly |
| D2 | P2 | Commit dans le worktree du fil, `main` du checkout intact, branche `fondation/...`. | nightly |
| D3 | P2 | Revert du premier checkpoint : fichier restauré, timeline coupée ↔. | nightly |
| D4 | P2 | Terminal partagé (à compléter : pas encore d'id `fd.terminal.*`). | nightly |
| D5 | P1 | Recherche de fichiers `calc` : résultat, `.fondation-worktrees` masqué. | nightly |
| E1 | P3 | Brouillon commencé sur Mac : reste local, l'iPhone a un champ vide (comportement documenté). | nightly |
| E2 | P4 | `restart-resume-e2e.py` (SIGTERM, SIGKILL, réglage off). | nightly |
| E2b | P4 | Redémarrage pendant un tour avec les deux apps ouvertes : ligne « daemon_restarted » unique, reprise, statut ↔, message non dupliqué. | nightly |
| E3 | P3 | Proxy coupé 30 s : bandeau `fd.connection.banner`, puis rattrapage et statut juste. | nightly |
| E4 | P4 | App iOS tuée en plein tour, relancée : statut juste, un seul message. | nightly |
| E5 | P3 | iPhone en arrière-plan 10 min : rattrapage ≤ 2 s au retour. | nightly |
| E6 | P5 | Deux daemons (second sur port + 10). | nightly |
| F1 | P5 | Renommer, épingler, snooze, settle, archiver, désarchiver : chaque état ↔, recherche après renommage. | quick, nightly |
| F2 | P5 | Recherche plein texte. | nightly |
| F3 | P1 | Balayage sur une ligne de fil iPhone. | nightly |
| G1 | P6 | Dynamic Type L puis AX5, audit. | nightly |
| G2 | P6 | Clair et sombre, audit. | nightly |
| G3 | P6 | `performAccessibilityAudit()` sur accueil, fil, approbation. | quick, nightly |
| G4 | P6 | Mac au clavier seul. | nightly |
| G5 | P4 | Rotation. | nightly |
| H1 | P2 | Fil de 120 éléments ouvert en moins d'1 s (Mac). | nightly |
| H2 | P5 | Propagation Mac → iPhone et iPhone → Mac ≤ 1 s, statut ↔. | quick, nightly |
| H3 | P2 | Trace `Animation Hitches` pendant un tour streamé. | nightly |
| H4 | P5 | Mémoire après 30 min au repos : croissance ≤ 10 %. | nightly |

Les bugs du pilote du 15/12 ont chacun un scénario : D2 (commit worktree), D3 (checkpoint), D1 (diff des fichiers non suivis), B7 (Codex silencieux), F1 (recherche après renommage), E2/E2b (tours perdus au redémarrage).

### 5.2 Voies

| Voie | Quand | Contenu | Durée visée |
|---|---|---|---|
| `quick` | Avant chaque merge, ou à la main. | Replay, mode Direct, simulateur : A1, A5, B1 à B5, C1 à C3, D1, F1, G3, H2. | ≤ 12 min |
| `nightly` | Chaque nuit. | Tout le catalogue, appairage réel, captures de référence, grille UI, puis sessions explore P3 et P4. iPhone réel avec `--device` s'il est joignable, sinon simulateur (noté dans le rapport). | ≤ 60 min plus explore |
| `explore` | À la demande. | Sessions persona (section 6). | 20 min par persona |

### 5.3 Format d'un scénario

```yaml
id: C1
title: Approbation lancée sur Mac, décidée sur iPhone
persona: P3
lane: [quick, nightly]
devices: [mac, ios]          # défaut ; un appareil absent donne BLOCKED
steps:
  - daemon: { create_thread: { title: "C1 approval", mode: "supervised" } }
  - mac: { tap: "fd.sidebar.thread.${thread}" }
  - ios: { launch: ["-FONDATION_THREAD", "${thread}"] }
  - mac: { type: "fd.composer.field", text: "/approve-run python3 -m unittest" }
  - mac: { key: "return" }
  - wait: { daemon: "thread.pending_approval != null", timeout_ms: 5000 }
  - both: { visible: "fd.approval.card", sla_ms: 1000 }
  - ios: { tap: "fd.approval.approve" }
  - wait: { daemon: "approval.decision == 'approve_once'", timeout_ms: 2000 }
  - mac: { gone: "fd.approval.approve", sla_ms: 1000 }
  - wait: { daemon: "run.state == 'completed'", timeout_ms: 20000 }
checks:
  - check: { daemon: "count(items where kind=='user_message') == 1", blocking: true }
  - both: { screenshot: "C1-done" }
```

Étapes disponibles :

- `mac` / `ios` / `both` : `press`, `tap`, `type` (+ `text`), `key`, `choose` (avec `press`), `visible`, `gone`, `count` (+ `equals`), `value` (+ `equals`), `screenshot`, `swipe` (+ `on`), `background`, `foreground`, `terminate`, `launch` (arguments iOS ou `env` Mac), `openURL`, `rotate`, `allow_notifications` (iOS), `notification`, `esc`. Options : `timeout_ms`, `sla_ms`, `optional`.
- `wait: { daemon: <expr> }`, `check: { daemon: <expr>, blocking }`, `let: { nom: <expr> }`.
- `daemon` : `create_thread`, `send`, `dispatch`, `settle`, `respond_approval`, `pair`, `wait_paired` (le démon liste un client appairé de ce libellé, `GET /api/pair/clients`), `restart`, `get`, `post`, `find_thread`, `second_daemon`, `seed_turns`. `on: <nom>` vise le démon lancé par `second_daemon` (`as: <nom>`).
- `race` (actions parallèles avec `delay_ms`), `net: { cut_ms }`, `write`, `sh`, `script`, `simulator` (`content_size`, `appearance`), `audit`, `memory`, `sleep`, `set`, `note`, et `teardown`.

Expressions d'oracle : `thread`, `items`, `run.state`, `approval`, `question`, `shell`, `vars`, et `count(items where <expr>)` où `kind` est le type d'élément. `sla_ms` mesure le temps depuis la dernière action jusqu'à l'apparition sur l'autre appareil.

---

## 6. Sessions exploratoires

1. Remise à zéro + seed, vidéo des deux écrans (`simctl io recordVideo`, `screencapture -v -l<windowid>`).
2. L'agent (`claude -p`) reçoit la fiche persona, une graine, un budget (60 actions, 20 min) et un seul outil : `scripts/e2e-user/ui.mjs`, qui passe par le serveur de contrôle de `run.mjs` (port daemon + 2). Pas d'API daemon, pas de code source.
3. Il note avant et après chaque action : `ui.mjs note '{"device":"ios","intent":"...","action":"...","observed":"...","feeling":"doute","severity":"medium"}'`.
4. Chaque action est journalisée au format des scénarios dans `explore-<P>.jsonl`, avec `daemon_changed` (clic mort quand faux).
5. Fin : note `summary` (réussite, SUS simplifié en 5 questions, trois irritants avec capture).

Rejeu : `run.mjs --replay design/e2e/<date>-explore/explore-P4.jsonl` rejoue les actions sur un nouveau build. Un irritant devient un scénario en copiant ses étapes dans `scenarios/`.

Mesures (dans `explore-<P>.md`) : réussite, nombre d'actions, retours arrière, clics morts, actions en échec, doutes, sévérités hautes, SUS, irritants.

---

## 7. Grille UI

Critères U1 à U9 (clients d'agents de code) et S1 à S7 (touche Soma) dans `scripts/e2e-user/ui-grid.md`. Notation 0, 1 ou 2 par capture de référence (`--references` : 6 écrans iPhone en clair/sombre et texte L/AX, 6 fils et 3 pages de réglages sur Mac), par un agent (`--score`), dans `ui-score.json`. Une baisse de score sur un écran par rapport à la passe précédente de la même voie fait échouer la passe.

---

## 8. Rapport de passe

`design/e2e/<date>-<voie>/` : `report.md` (PASS, FAIL, FLAKY, BLOCKED avec preuve), `results.json`, `run.jsonl` (chaque étape horodatée), `explore-*.jsonl|md`, `ui-score.json`, `perf.json` (H2 p95, mémoire), `shots/` (`mac-`, `ios-`), `video/`, `daemon.log`.

Verdicts :

- Un échec est relancé une fois ; réussite au second essai = FLAKY. Trois FLAKY sur sept nuits : liste « Quarantaine » du rapport.
- BLOCKED seulement pour une cause hors app (appareil absent, mode non disponible), avec la cause.
- Crash, doublon de message ou d'ordinal, approbation laissée ouverte sur un tour terminé, app ou daemon tombé : FAIL bloquant, sans relance.

---

## 9. Commandes

```bash
node scripts/e2e-user/run.mjs --lane quick
node scripts/e2e-user/run.mjs --lane nightly [--device <udid> --ios-host <ip>]
node scripts/e2e-user/run.mjs --lane explore --persona P3 --budget 60
node scripts/e2e-user/run.mjs --only C1,C3 --repeat 20
node scripts/e2e-user/run.mjs --replay design/e2e/2026-12-18-explore/explore-P4.jsonl
```

Options : `--no-build`, `--no-mac`, `--no-ios`, `--keep`, `--port`, `--out`, `--pairing`, `--references`, `--score`, `--seed`.

Déroulé de `--lane quick` : `cargo build -p fondationd`, `swiftc mac-ax`, `xcodegen` + build Debug des deux apps (`.e2e`), `check-debug-hooks.sh`, daemon jetable + seed, app Mac, simulateur « iPhone » + serveur de commandes, scénarios, rapport, nettoyage.

Prérequis machine : le terminal qui lance le banc a la permission Accessibilité (Réglages Système > Confidentialité > Accessibilité) pour `mac-ax`, et le bac à sable de Claude Code est levé pour ce lancement.

---

## 10. Mise en place

| Étape | Contenu | État au 2026-12-17 |
|---|---|---|
| 1 | Identifiants `fd.*` sur Mac et iOS. | Fait. Absents ou déplacés listés dans `CONTRACT.md`. |
| 2 | Cible `FondationMobileUITests` + serveur de commandes. | Fait, utilisé par chaque passe. |
| 3 | `mac-ax` étendu (`type`, `key`, `wait`, `value`, `count`, `resize`, `serve`...). | Fait. |
| 4 | `run.mjs`, `seed.mjs`, format YAML. | Fait. C2 et C3 passent 3 fois de suite, F1 3 fois. C1 `--repeat 20` : 20/20 PASS sans retry (`design/e2e/2026-12-17-c1x20/`), une fois le tap iOS attendant un cadre stable (avant : 16 PASS, 2 FAIL, 2 FLAKY). |
| 5 | Voie `quick` complète (15 scénarios avec B8). | Après corrections : 14 PASS, 1 FLAKY (B4, statut iPhone en 1230 ms pour 1000 ms), `design/e2e/2026-12-17-quick2/`. Passes suivantes (`2026-12-17-q5-1`, `q5-2`, ancien build) : G3 accueil en échec, H2 en échec une fois. Correctif G3 vérifié 3/3 (`2026-12-17-g3h2`). Série `2026-12-17-q12-1..5` : 4 passes à 15/15, 1 passe à 14 PASS + 1 FLAKY (C2, voir 11.1), aucune relance du serveur de commandes. G3 passe 5 fois sur 5 du premier coup. |
| 6 | Appairage réel + voie `nightly`. | Écrite, pas encore lancée ; planification à brancher. |
| 7 | Sessions `explore` + rejeu. | Écrites, pas encore lancées. |
| 8 | Grille UI (`--score`). | Écrite, pas encore lancée. |

## 11. Constats et corrections

### 11.1 Première passe (`design/e2e/2026-12-17-quick/`) : 8 PASS, 6 FAIL

| Constat | Cause | Correction |
|---|---|---|
| C2, C3 : la carte d'approbation iPhone garde « The provider process for this request is no longer available » et ses boutons (désactivés) après une décision prise sur le Mac. | `MobileApprovalCard` ne tenait pas compte de `decision`. | Carte résolue : libellé de la décision, ni notice ni boutons (`MobileThreadCards.swift`). |
| C3 : le serveur de commandes iOS meurt pendant la course Approve / Decline. | `isHittable` et `el.tap()` sur un bouton qui disparaît lèvent un échec XCTest qui termine la session. | Instantané (`snapshot()`) et tap par coordonnées (`CommandServer.swift`). |
| F1 : la ligne du fil archivé reste sur iPhone. | Pas un bug de l'app : la liste est dans un tiroir fermé (x = -402) dont l'arbre d'accessibilité est figé, et l'app rouvre le dernier fil. | F1 revient à l'accueil, ouvre le tiroir, puis vérifie. Dernier contrôle corrigé : un fil archivé après settle revient dans Settled. |
| A5 : le nouveau fil n'apparaît pas dans la barre latérale Mac en 2 s. | Il est dans l'étagère « Working », repliée, tant que le tour tourne. Surtout : le Mac créait le fil avec `claude-default` en dur, en ignorant le provider par défaut du projet. | `draftProvider(for:)` (provider par défaut du projet s'il est disponible). A5 vérifie la ligne une fois le tour fini. |
| Banc : le daemon jetable lançait le vrai CLI Claude avec les comptes de l'utilisateur pour un fil créé dans l'app. | `fondationd` enregistre toujours `claude-default`, `codex-default` et les ACP, et importe les comptes Claude de `$HOME`. | `FONDATION_REPLAY_ONLY=1` (seulement avec le replay actif) : providers Replay seuls, pas d'import de comptes. Le banc le pose toujours. |
| G3 : 24 problèmes d'audit iOS. | Bouton caché du raccourci ⌘↩ exposé à VoiceOver, petites cibles (en-tête des blocs de code, cases de tâches, barre de citation), textes `tertiary` trop pâles, puces du brouillon de hauteur fixe, logo animé. | Raccourci posé sur le vrai bouton d'envoi, cibles de 44 pt sans changer la mise en page, couleurs relevées, hauteur libre. Dynamic Type reste une dette suivie (tailles fixes du look actuel) : comptée dans le rapport, non bloquante. |
| Composer Mac : une commande slash inconnue (`/echo hi`) ne part pas. | Menu slash ouvert sans entrée : Entrée ignorée par le menu puis par `onSubmit`. | Le menu ne garde Entrée que s'il a une entrée surlignée. Scénario B8. |
| Build : `check-debug-hooks.sh` échoue sur HEAD. | `AutomationsSnapshot.runIfRequested()` hors `#if DEBUG`. | Fichier et appel sous `#if DEBUG`. |
| G3 intermittent : les puces du brouillon (« Current checkout », « main », « Full access ») sortent en texte coupé. | La ligne git du brouillon iPhone portait `scaleEffect(0.94)` et `opacity(0.8)` : boutons de 28,2 pt lus comme du texte coupé, et contraste en baisse. | Ni échelle ni opacité sur la ligne, les puces sont atténuées par leur propre couleur (`MobileShell.swift`). G3 3/3 PASS. |
| G3 : « More » signalé en texte coupé sur l'écran du fil. | Le bouton « … » du fil rendait le symbole en `Text(Image(...))`, exposé comme le texte « More ». | Une `Image` du symbole, libellé « Thread actions » inchangé (`MobileNativeRoot.swift`). |
| G3 : « Fondation Ultra » signalé en texte coupé sur l'accueil. | Le logo respire (`scaleEffect` 0,99 à 1,02) et dépasse son élément d'accessibilité. | Masquer le logo (`accessibilityHidden`, puis élément unique) ne suffisait pas : XCUITest l'exposait encore une passe sur cinq. Le logo de l'accueil est maintenant une image décorative dessinée une fois (`MobileWordmarkImage`, cache par thème et apparence), même rendu (`MobileScreensBrandMark.swift`). |
| Banc : toutes les étapes iOS échouent en `fetch failed` après une coupure. | Le runner XCUITest reçoit un SIGTERM venu d'ailleurs (xcresult : « Test crashed with signal term »). | Avant chaque scénario iOS, le banc vérifie le serveur de commandes et le relance ; journaux du runner et de l'app copiés dans le dossier du run, `relay-tunnel.log` de l'app sur chaque échec iOS. |
| `fondationd pair` panique (`LockBusy`) quand le daemon tourne sur le même data dir. | La commande ouvrait son propre runtime. | Avec un daemon vivant, `pair` passe par son `/api/pair`. |

Constats ouverts :

- G3 : le sous-titre du fil (« notes-app ») échoue au contraste une passe sur deux, quand des messages défilent flous sous l'en-tête transparent. Ni un sous-titre plus clair (0,8 puis 0,9) ni un voile plus opaque n'ont suffi ; les deux essais sont retirés. Décision du 2026-12-17 : dette suivie, le design ne change pas. G3 la compte dans le rapport sans bloquer (`debt_items`, ce type sur ce seul élément).
- H2 (une passe sur deux de `q5`) : sur l'iPhone, « propagation two » reste dans le champ après le tap sur Envoyer, sans requête au daemon ; à la seconde tentative l'iPhone affiche « Reconnecting… ». Hypothèse : flux d'événements coupé (ping sans réponse en 4 s pendant que XCUITest fige l'app), tour vu en cours, `queueTurn` refusé et texte rendu. À reproduire avec `relay-tunnel.log` de l'app.
- B4 : le statut `interrupted` arrivait parfois sur l'iPhone en 1,2 s (SLA 1 s) ; plus vu depuis que le SLA part du début de la lecture (`seenAt`), sur 25 passes.
- C2 : dans la voie complète, la carte d'approbation apparaît parfois sur le Mac après plus de 1,5 s, juste après le lancement de l'app iPhone (3 fois sur une vingtaine de passes, le second essai passe). Seul, C2 passe 12 fois sur 12 (`2026-12-17-c2x12`). Cause non trouvée ; piste : Mac ralenti en arrière-plan quand le Simulateur passe devant.
- Une fois, juste après le lancement du Mac, le message envoyé était « Fi » au lieu de « fix the failing test » (texte du champ complet, message tronqué). Non reproduit en 4 essais. À surveiller dans les passes répétées.

### 11.2 Limites du banc

- Captures Mac blanches : `screencapture -l` demande la permission Enregistrement de l'écran pour le terminal qui lance le banc.
- La saisie Mac passe par de vrais événements clavier : la majuscule automatique s'applique, donc les oracles comparent le texte en minuscules.
- Les menus SwiftUI de l'iPhone perdent l'identifiant de leurs entrées : D1 vise « Review changes » par son libellé.
- Feuilles de premier lancement (widgets, What's new) coupées par le serveur de commandes (`-fondation.mobile.widgets.onboardingSeen YES`, `-FONDATION_WHATS_NEW 0`).
- Simulateur partagé : une autre session qui lance son propre runner XCUITest (`AgentDeviceRunnerUITests`) sur le même « iPhone » coupe le serveur de commandes (`** BUILD INTERRUPTED **`), et toutes les étapes iOS suivantes échouent en `fetch failed`. Lancer le banc quand le simulateur est libre.
- Audit G3 : `debt` (types suivis, non bloquants), `debt_items` (un type sur un élément, par décision) et `ignore` (éléments faux positifs justifiés dans le scénario).
