# Automations Fondation : un gestionnaire d'automatisations à modèles

Statut : spécification de travail, 16 décembre 2026. Ce document décrit le gestionnaire
d'automatisations de Fondation et son premier modèle, le « Nightly issue fixer » : des issues
GitHub marquées d'un label sont corrigées une par une pendant la nuit, chacune dans sa propre copie
de travail, avec une PR brouillon, un rapport PDF et un commentaire sur l'issue.

Maquette validée : `docs/mockups/automations-mockup.html`.

Décisions du mainteneur, non rediscutées ici :
- source des issues : GitHub, sur **n'importe quel dépôt ajouté comme projet** dans Fondation,
  exactement comme l'onglet Issues (même chemin de données : `activity.rs`,
  `/api/activity/issues`, `IssueDetailPage.swift`). Portée d'une automatisation : « tous les
  projets » ou une sélection de projets. Aucun dépôt codé en dur ;
- sélection : seulement les issues ouvertes qui portent un label, `fondation:auto` par défaut,
  modifiable par automatisation ;
- sortie de chaque correctif : une branche dans un worktree neuf du projet, une PR **brouillon**
  avec le rapport PDF (lien et résumé), un commentaire sur l'issue. **Jamais de merge** ;
- l'écriture GitHub passe par un trait ; les tests et les essais utilisent un faux qui ne touche
  jamais GitHub ;
- fenêtre de nuit par défaut 01:00–06:00 (heure locale), budget par défaut 10 USD par nuit : plus
  aucune nouvelle issue n'est commencée quand la dépense estimée atteint le budget.

Hors périmètre de la phase 1 : les autres modèles de la galerie (CI failure triage, Morning PR
digest, Weekly deps update, Release notes, Blank automation) sont affichés « Bientôt » et ne
peuvent pas encore être créés ; GitLab et les autres forges ; le merge automatique (jamais).

## 1. Vocabulaire

| Terme | Sens |
|---|---|
| Automatisation | Une instance créée depuis un modèle : nom, portée, déclencheur, réglages, file, historique. |
| Modèle | Préremplit déclencheur, étapes et sortie. Phase 1 : `nightly_issue_fixer` seul actif. |
| File (queue) | Issues retenues pour la prochaine nuit, dans l'ordre de passage. Réordonnable. |
| Nuit (run) | Un passage du runner : début, fin, raison d'arrêt, dépense, éléments traités. |
| Élément (run item) | Une issue traitée pendant une nuit : statut, essais, durée, coût, branche, PR, rapport, journal. |
| Rapport | Une page HTML puis PDF par correctif : cause, schéma, extrait du diff, captures, vérification. |
| Digest | Résumé de fin de nuit (corrigées / échouées / bloquées), affiché « Needs your review ». |

## 2. Architecture

```
 Mac / iPhone / iPad                 fondationd
 ┌────────────────────────┐  HTTP   ┌──────────────────────────────────────────────┐
 │ Automations : barre    ├────────►│ fondation-automations (nouvelle crate)       │
 │ latérale, page, galerie│         │  modèle, store SQLite, watcher, runner,      │
 │ Quick Look du PDF      │◄────────┤  fenêtre/budget, rapport HTML, schéma SVG    │
 └────────────────────────┘         │                                              │
                                    │ fondation-remote/automations_glue.rs         │
                                    │  IssueSource  → activity.rs (gh issue list)  │
                                    │  AgentRunner  → CreateThread(worktree)+turn  │
                                    │  Workspace    → git (commit, diff, stat)     │
                                    │  GithubWriter → git push + gh pr --draft     │
                                    │  PdfRenderer  → fondation-report-pdf (Swift) │
                                    │  tick         → schedule_options (minuterie) │
                                    └──────────────────────────────────────────────┘
```

### 2.1 Crate `fondation-automations`

Nouvelle crate, sur le modèle de `fondation-bots` : elle ne dépend que de `fondation-store` et de
crates génériques. Tout ce qui touche le runtime passe par des traits (`host.rs`) que
`fondation-remote` implémente dans `automations_glue.rs`. Les tests de la crate utilisent des faux
pour chaque trait (projets, issues, agent, git, GitHub, PDF, horloge).

Modules : `model`, `templates`, `store`, `window` (fenêtre et budget), `queue` (watcher),
`runner`, `prompt`, `summary` (JSON de fin d'agent), `diagram` (SVG), `report` (HTML), `api`.

### 2.2 Réutilisations

- **Issues** : `IssueSource` liste les projets comme `activity::unique_projects` et les issues avec
  `GitService::list_issues` (même `gh issue list` que l'onglet Issues), filtrées par label. Le
  rafraîchissement de l'onglet Issues (`/api/activity/issues`) nourrit aussi le watcher avec la
  liste qu'il vient de lire, sans second appel `gh`.
- **Worktree et agent** : un fil `CreateThread { use_worktree: true, link_origin: "automation" }`
  dans le projet de l'issue, puis `SendTurn`, comme l'étape `agent` des Workflows. Le worktree est
  donc créé par l'effet `EnsureWorktree` habituel (script de setup, sous-modules, layout du
  projet), et le fil reste ouvrable pour suivre l'agent en direct.
- **Minuterie** : pas de nouveau timer. La boucle de `schedule_options::spawn_time_scheduler`
  (20 s) appelle `automations_glue::on_scheduler_tick`. Le début de nuit est décidé par
  `schedule_options::fixed_time_due` avec des `ScheduleOptions { mode: "fixed_time",
  time_of_day, weekdays }` tirées du déclencheur de l'automatisation ; la fin de fenêtre et le
  rattrapage (démon éteint à 01:00) par `window.rs`.
- **Fournisseurs** : le moteur par défaut est le fournisseur par défaut du projet (Claude), ou
  celui choisi dans les réglages (`provider`, `model`).

## 3. Modèle

```rust
Automation {
  id: "aut_…", template: NightlyIssueFixer, name, enabled,
  scope: All | Projects([project_id]),
  trigger: { time_of_day: "01:00", end_time: "06:00", weekdays: [0..6] },
  settings: { label: "fondation:auto", budget_usd: 10.0, provider: Option, model: Option,
              max_tries: 2, draft_pr: true, issue_timeout_minutes: 90 },
  created_at, updated_at
}
QueueItem { automation_id, project_id, project_name, number, title, url, position,
            state: queued | done | removed, attempts, added_at }
Run { id: "arun_…", automation_id, started_at, ended_at, status: running | done | interrupted,
      stop_reason: queue_empty | window_end | budget | stopped | disabled | interrupted,
      manual, spent_usd, digest_seen }
RunItem { id, run_id, project_id, number, title, url, status, tries, started_at, ended_at,
          duration_ms, cost_usd, cost_source: provider | estimate, branch, pr_url,
          report_path, thread_id, summary (JSON), log }
```

Statuts d'un élément : `queued` → `running` (↔ `waiting`) → `fixed` | `failed` | `blocked` | `skipped`.
`waiting` (« Needs you ») : une carte du tour est ouverte (approbation, question, secret) et l'agent
attend la réponse. Ce n'est pas un essai manqué. L'attente finit avec la réponse, la fin de la carte
ou le délai de l'issue ; dans ce dernier cas l'élément est `blocked` et aucun essai n'est compté.
`blocked` : l'agent dit qu'il lui manque quelque chose (secret, accès, décision) ; `skipped` :
l'issue n'avait plus le label ou était fermée au moment de la prendre ; `failed` : deux essais sans
correctif vérifié, ou une erreur (worktree, push, PR).

### 3.1 Tables SQLite (`fondation-store/src/automations.rs`)

`automations`, `automation_queue` (clé unique `automation_id, project_id, number`),
`automation_runs`, `automation_run_items`. Colonnes JSON pour `scope`, `trigger`, `settings` et
`summary`, comme les bots. Clés KV : `automations.stopped` (arrêt global).

## 4. Pipeline d'une nuit

`Watch issues → Worktree → Fix → Tests → Screens + diagram → PDF → Draft PR`

1. **Watcher** (toutes les 10 min, et à chaque rafraîchissement de l'onglet Issues) : pour chaque
   automatisation active, les issues ouvertes portant le label dans les projets de la portée
   entrent dans la file (à la fin). Une issue encore en file qui a perdu le label ou est fermée en
   sort (`removed`). Une issue déjà traitée (`done`) n'y revient que par « Requeue ». L'utilisateur
   réordonne, retire, remet en file par l'API.
2. **Début** : à l'heure du déclencheur (`fixed_time_due`), ou au premier tick dans la fenêtre si
   aucune nuit n'a commencé depuis le début de la fenêtre (démon redémarré, Mac réveillé). Une
   seule nuit à la fois par automatisation, et une seule issue à la fois pour tout le démon. Un
   élément `waiting` ne compte pas : l'issue suivante commence, avec trois éléments en attente au plus
   par nuit. Son agent reprend dès la réponse, même si une autre issue est au travail ; aucune
   nouvelle ne commence avant la fin des deux.
3. **Avant chaque issue** : arrêt global ? automatisation désactivée ? encore dans la fenêtre ?
   dépense de la nuit < budget ? L'issue a-t-elle toujours le label ? Sinon la nuit s'arrête (ou
   l'élément est `skipped`).
4. **Worktree + Fix** : un fil en worktree dans le projet, titre `🌙 #212 <titre>`, consigne forte
   (section 5). Jusqu'à `max_tries` essais (2) : le second essai est un nouveau tour du même fil
   avec la raison de l'échec du premier.
5. **Tests** : l'agent lance les tests du projet et les rapporte dans son résumé JSON ; un
   correctif n'est `fixed` que si `status = "fixed"` et aucun test en échec.
6. **Preuves** : captures avant/après déposées par l'agent dans le dossier de preuves (section 6),
   capture web sans tête si l'agent donne une `preview_url` et qu'un Chrome est présent ; sinon
   le rapport dit pourquoi il n'y en a pas. Schéma SVG de ce qui a changé (résumé `flow`, sinon
   dossiers touchés).
7. **Rapport** : HTML (mise en page de la maquette) puis PDF local
   (`automations/<id>/<run>/<issue>.pdf` sous le dossier de données).
8. **Sortie** : commit des changements dans le worktree, `git push` de `auto/<n>-<slug>`, PR
   **brouillon** (corps : résumé, schéma Mermaid, tests, risque, emplacement du PDF), commentaire
   sur l'issue avec le lien de la PR. Jamais de merge.
9. **Fin de nuit** : file vide, fin de fenêtre (l'issue en cours se termine, aucune nouvelle ne
   commence), budget atteint, arrêt global ou automatisation désactivée. Le digest est écrit et
   une notification part (l'app la montre, section 8).

### 4.1 Garde-fous

- seulement les issues avec le label ; une copie de travail par issue ; jamais de merge ;
- budget par nuit : coût par issue lu dans les données d'usage du fournisseur (session Claude :
  `usage` × prix du modèle) quand c'est possible, sinon estimation par tokens (caractères / 4) ;
- délai par issue (90 min par défaut) : au-delà le tour est arrêté et l'essai compte comme échec ;
- arrêt global `POST /api/automations/stop` : la nuit en cours arrête le tour de l'agent et
  s'arrête ; `resume` lève l'arrêt ;
- redémarrage du démon : une nuit `running` devient `interrupted`, son élément `running` ou `waiting` devient
  `failed` (« interrupted by a daemon restart ») et l'issue revient en tête de file si des essais
  restent ; si l'on est encore dans la fenêtre, le tick suivant démarre une nouvelle nuit ;
- l'écriture GitHub est derrière `GithubWriter` ; aucune méthode de merge n'existe sur ce trait.

## 5. Consigne de l'agent

La consigne (`prompt.rs`) exige, dans l'ordre : lire l'issue (`gh issue view`), reproduire,
corriger la cause (pas le symptôme), ajouter ou ajuster des tests, lancer les tests du projet,
ne pas committer ni pousser (le runner s'en charge), ne jamais toucher d'autres branches, puis
écrire le résumé JSON dans le fichier indiqué et le recopier en fin de message dans un bloc
```` ```json ````. Schéma :

```json
{ "status": "fixed | blocked | failed", "cause": "…",
  "changes": [{"file": "…", "what": "…"}],
  "tests": {"command": "…", "passed": 312, "failed": 0, "total": 312, "notes": "…"},
  "risk": "low | medium | high", "risk_notes": "…",
  "flow": [{"label": "Relay tunnel", "changed": false}, {"label": "UsageStore", "changed": true}],
  "blocked_reason": "…", "preview_url": "…", "pr_title": "…" }
```

## 6. Preuves et rapport

- Dossier de preuves par issue : `<data>/automations/<id>/<run>/<issue>/evidence/`, hors du
  dépôt (rien ne pollue la PR). L'agent y dépose `before-*.png` et `after-*.png` quand le projet a
  une interface et qu'il peut la lancer (simulateur : `xcrun simctl io booted screenshot`, app
  Mac : `screencapture`, web : navigateur sans tête). La consigne indique la nature du projet
  (Apple, web, autre) détectée par le glue.
- Schéma : SVG généré en Rust (nœuds du `flow`, les nœuds changés en rose), aussi écrit à côté
  du rapport (`<issue>.svg`).
- Rapport HTML : en-tête (marque, date), titre, dépôt · branche · PR, quatre faits (statut,
  fichiers +/−, tests, durée), 1. Cause, 2. Ce qui a changé (schéma + liste), extrait du diff,
  3. Avant / après (ou la raison de leur absence), 4. Vérification (tests, essais, coût, risque).
- PDF : `fondation-report-pdf` (petit outil Swift, `apple/Tools/FondationReportPDF`, WKWebView
  `createPDF` découpé en pages A4 puis assemblé avec PDFKit), cherché dans
  `FONDATION_REPORT_PDF_HELPER`, à côté du démon, puis dans `Contents/Helpers` de l'app ; à défaut
  Chrome sans tête (`--print-to-pdf`) ; à défaut le script Swift exécuté par `xcrun swift` ;
  sinon le rapport reste en HTML et l'élément le dit. Aucun service externe.

## 7. API

Toutes sous `/api/automations`, mêmes erreurs que les autres routes (`(status, message)` texte),
écritures refusées en 403 sans la portée `orchestration:operate`.

| Méthode | Route | Rôle |
|---|---|---|
| GET | `/api/automations` | liste + `needs_review`, `queued`, `next_run_at`, `stopped` |
| GET | `/api/automations/templates` | galerie (actif / bientôt) |
| POST | `/api/automations` | `{template, name?, scope?, settings?, trigger?}` |
| GET | `/api/automations/{id}` | détail : automatisation, file, dernière nuit, revue, stats |
| PATCH | `/api/automations/{id}` | nom, enabled, scope, trigger, settings |
| DELETE | `/api/automations/{id}` | supprime (fichiers de rapports compris) |
| GET | `/api/automations/{id}/queue` | file dans l'ordre |
| POST | `/api/automations/{id}/queue/refresh` | relance le watcher |
| POST | `/api/automations/{id}/queue/reorder` | `{order: [item_key…]}` |
| POST | `/api/automations/{id}/queue/{key}/remove` | retire de la file |
| POST | `/api/automations/{id}/queue/{key}/requeue` | remet en file (aussi « Retry ») |
| GET | `/api/automations/{id}/runs` | historique |
| GET | `/api/automations/{id}/runs/{run}` | nuit + éléments |
| GET | `/api/automations/{id}/items/{item}/report.pdf` | le PDF (`.html` aussi) |
| POST | `/api/automations/{id}/review/{item}/dismiss` | sort l'élément de « Needs your review » |
| POST | `/api/automations/{id}/run-now` | `{limit?, ignore_window: true}` pour les essais |
| POST | `/api/automations/stop` · `/resume` | arrêt global |

`item_key` = `<project_id>:<number>`.

## 8. Interface

### 8.1 Mac

- Barre latérale : section « Automations » au-dessus de « Bots », une ligne par automatisation
  (glyphe sur dégradé, nom, pastille rose = éléments qui attendent une revue, point vert = active,
  gris = désactivée). « + » ouvre la galerie de modèles. La section reste visible vide (« + »
  seul) pour qu'on la découvre.
- Page : en-tête (glyphe, nom, portée · label, pilule « 🌙 Tonight 01:00 · N queued »), onglets
  Overview / Queue / Runs / Reports / Settings.
  - Overview : bande du pipeline, « Needs your review » (PDF, PR, Retry), « Tonight's queue »
    (glisser pour réordonner), quatre tuiles (corrigées cette semaine, taux de réussite, temps
    moyen, coût de la dernière nuit).
  - Queue : la file complète, retirer / remonter / ouvrir l'issue (IssueDetailPage).
  - Runs : nuits avec raison d'arrêt, dépense, éléments.
  - Reports : tous les rapports, ouverture en Quick Look.
  - Settings : nom, portée (tous / sélection de projets), label, fenêtre, jours, budget, moteur,
    essais, PR brouillon, activer, Run now, supprimer.
- Galerie : Nightly issue fixer (actif) ; CI failure triage, Morning PR digest, Weekly deps
  update, Release notes, Blank automation marqués « Coming soon ».
- Notification locale quand une nuit se termine (digest non vu).

### 8.2 iPhone / iPad

Liste « Automations » et la même page en listes groupées natives ; le PDF s'ouvre en Quick
Look ; glisser pour Retry / Remove sur la file.

## 9. Phases

| Phase | Contenu | État |
|---|---|---|
| P1 | crate, store, watcher, runner, rapport HTML/PDF, API, Mac, iOS, faux GitHub, tests | cette branche |
| P2 | pièce jointe PDF hébergée (release asset ou stockage), captures automatiques sans agent | à faire |
| P3 | modèles « bientôt » (CI triage, digest PR, deps, release notes, vierge) | à faire |

## 10. Mise en place côté utilisateur

- `gh auth login` sur le Mac (la même session que l'onglet Issues) avec droit d'écriture sur les
  dépôts visés ;
- créer le label `fondation:auto` (ou celui choisi) sur chaque dépôt et le poser sur les issues à
  confier à la nuit ;
- Mac allumé (ou réveil programmé) pendant la fenêtre ; Fondation garde le Mac éveillé pendant une
  nuit en cours comme pendant un tour.
