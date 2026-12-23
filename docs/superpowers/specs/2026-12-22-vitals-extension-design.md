# Extension Vitals : l'état du Mac dans Fondation

Date : 2026-12-22. Statut : validée le 2026-12-22, codée. Cible : 0.2.1 ou après. La 0.2.0 est gelée et n'est pas touchée.

## 1. Objectif

Voir l'état du Mac en direct, sur le Mac et à distance sur l'iPhone et l'iPad, à partir du code de mesure de l'app Vitals. C'est aussi la première vraie extension hors processus (niveau B) prévue par `docs/audits/2026-12-17-core-extensions-audit.md`, phase 8 : son écran est décrit par l'extension et dessiné par les apps.

### Décisions prises

| Sujet | Décision |
|---|---|
| Source des mesures | Vitals, commit `6b48c4e` (1.3.1, MIT). Les modifications non commitées de ce dépôt ne sont pas reprises |
| Forme | Extension de niveau B, dans son propre processus |
| Affichage | Composants de Fondation, dans l'esprit de Vitals, pas une copie au pixel |
| État par défaut | Activée. L'utilisateur peut la couper dans Settings > Extensions |
| Actions sur le Mac | Aucune : lecture seule |

### Critères de réussite

- L'écran s'ouvre sur le Mac, l'iPhone et l'iPad, et se met à jour toutes les 2 s.
- Écran fermé, le programme de mesure s'arrête en moins de 35 s et ne consomme plus rien.
- Un plantage du programme n'arrête ni le daemon ni les autres extensions.
- Aucun code propre à Vitals dans les vues des apps : une autre extension de niveau B obtient les mêmes possibilités avec son seul manifeste.

### Hors périmètre

Cleaner, icônes de barre des menus, IP publique, nom du Wi-Fi (il demande la localisation), latence, alertes, réglages de couleurs, historique conservé entre deux ouvertures, arrêt d'un processus, widget iPhone, mesure d'un hôte Linux ou Windows.

## 2. Vue d'ensemble

```
App Mac, iPhone, iPad
   |  GET /ext/dev.fondation.vitals/ui/vitals   (toutes les 2 s, écran visible)
fondationd (hôte d'extensions, ProcessExtension)
   |  JSON-RPC sur stdio : ui.render
fondation-vitals (Swift, démarré à la première demande)
   |  Mach, IOKit, SMC
macOS
```

Le chemin réseau, le jeton d'accès, l'arrêt sur inactivité, la limite de mémoire et le disjoncteur existent déjà (`crates/fondation-runtime/src/ext_host/`).

## 3. Le programme `fondation-vitals`

Emplacement : `apple/Tools/FondationVitals`, paquet Swift, macOS 15, deux cibles.

- **`VitalsCore`** : copie des lecteurs et échantillonneurs CPU, GPU, mémoire, réseau, disque, batterie, processus et capteurs, plus `VitalsSMC`, `Engine`, `History`, `Snapshots`, `Format`. Sans `Cleaner`, `PublicIP`, `Latency`, `Alerts`, `Config`. Un fichier `UPSTREAM.md` note le commit d'origine et la liste des fichiers ; la licence MIT est copiée et ajoutée à `NOTICE`.
- **`fondation-vitals`** : boucle JSON-RPC (`initialize`, `ui.render`, `state`, `event`, `shutdown`) et construction de l'écran à partir des mesures. Une méthode inconnue répond par une erreur, sans arrêter le programme.

Règles :

- Une mesure par seconde, historique de 60 points en mémoire. Il commence à l'ouverture de l'écran.
- `ui.render` répond avec la dernière mesure connue, sans attendre la suivante.
- Première demande : la plupart des valeurs ont besoin de deux lectures. L'écran arrive avec les sections dont la valeur existe, puis se complète.
- Une mesure absente (pas de batterie, pas de ventilateur, SMC illisible) retire sa section. Jamais de zéro inventé.
- Seul du JSON sort sur stdout. Les journaux vont sur stderr, sans nom de processus.
- Fin de stdin : le programme s'arrête, pour ne pas survivre au daemon.

## 4. Manifeste

```toml
id = "dev.fondation.vitals"
name = "Vitals"
version = "1.0.0"
summary = "Shows how your Mac is doing."
publisher = "Fondation"
min_core = ">=0.2.0"  # la branche porte encore 0.2.0, et l'hôte refuse une version trop basse
tier = "declarative"
default_enabled = true
removable = false

[resources]
max_memory_mb = 100
idle_shutdown_s = 30

[daemon]
command = "fondation-vitals"
activation = ["on_ui_open:vitals"]

[[contributes.surface]]
id = "vitals"
title = "Mac vitals"
icon = "gauge"
refresh_s = 2
platforms = ["macos", "ios", "ipados"]
```

Le titre est « Mac vitals » et non « Vitals » : sur l'iPhone, la ligne voisine s'appelle « Health », et « Vitals » seul se lirait comme une donnée de santé.

`idle_shutdown_s` compte depuis la dernière demande. Plusieurs appareils ouverts en même temps partagent le même programme.

## 5. Ajouts au système d'extensions

### 5.1 Manifeste : `icon` et `refresh_s`

Deux champs optionnels sur `Contribution` (Rust) et `ExtensionContribution` (Swift). `icon` est un nom pris dans une liste connue des apps ; un nom inconnu donne l'icône générique. `refresh_s` absent garde le comportement actuel : un seul chargement. Le client applique un minimum de 1 s.

### 5.2 Écrans créés à partir du manifeste

Aujourd'hui, `ContributionRegistry` ne connaît que les écrans enregistrés par le code des apps. Les surfaces des extensions `declarative` présentes dans `GET /api/extensions` y sont ajoutées à la lecture du catalogue, et retirées quand l'extension est coupée ou absente.

- **Mac** : la surface apparaît dans le panneau de droite et son menu « + ». `RightSurface.extensionView` sait déjà afficher un `DeclarativeSurface`.
- **iPhone et iPad** : une ligne par surface dans `MobileChatsDestinations`, après « Mac screen », qui ouvre `DeclarativeSurface` dans la navigation existante.
- Un écran enregistré par le code des apps garde la priorité sur une surface de même identifiant.

### 5.3 Actualisation

`DeclarativeSurface` recharge selon `refresh_s` :

- seulement écran visible et app active ; arrêt immédiat sinon ;
- jamais deux demandes en même temps : la suivante part après la réponse ;
- une réponse plus ancienne qu'une action déjà jouée est ignorée ;
- en cas d'échec, le dernier contenu reste affiché avec une étiquette discrète. L'écran d'erreur sert seulement quand rien n'a encore été reçu. Les essais s'espacent jusqu'à 30 s ;
- extension coupée (404 ou 409) ou arrêtée après plantages (503) : l'actualisation cesse et l'écran le dit.

Budget : 16 Ko au plus par réponse, puisque l'iPhone peut passer par le relais Connect.

### 5.4 Nouveaux composants

Ajouts dans `crates/fondation-protocol/src/ext_ui.rs` et `UINode.swift`. Le schéma reste additif.

| Composant | Contenu | Usage |
|---|---|---|
| `tabs` | `items: [{id, title, child}]` | Un onglet par module, choix gardé par l'app entre deux actualisations |
| `section` | `title`, `trailing?`, `child` | Titre et valeur principale d'un bloc |
| `gauge`, champs `style?` et `value_label?` | `style = "ring"` | Anneaux |
| `stacked_bars` | `series: [{name, tone}]`, `bars: [[f64]]`, `max` | Historique CPU, cœurs |
| `meter_list` | `rows: [{label, value, fraction?}]` | Processus, volumes, températures, détails |

Les couleurs sont des rôles (`primary`, `secondary`, `warning`, `critical`), jamais des codes : les apps gardent le thème, le mode clair ou sombre et le contraste. Chaque composant porte un libellé VoiceOver avec sa valeur. Un graphique est lu comme un résumé, pas barre par barre. Les changements de valeur ne sont pas annoncés à chaque actualisation.

Une app plus ancienne affiche « Not supported in this version » pour un composant inconnu, comme aujourd'hui.

### 5.5 Extension hors processus livrée avec l'app

`assembly.rs` enregistre Vitals avec son manifeste compilé (`include_str!`) et la commande résolue à côté de `fondationd`. Contrairement au chargement de développement, `PATH` n'est jamais consulté : un autre programme du même nom ne peut pas être lancé. Commande absente (Linux, daemon installé seul par Homebrew) : l'extension n'est pas enregistrée, un message de niveau info est écrit, et aucune entrée n'apparaît dans les apps.

## 6. L'écran

Cinq onglets : CPU, Memory, Disk, Network, Sensors. Les textes sont en anglais, comme le reste de l'app.

| Onglet | Contenu |
|---|---|
| CPU | Total et historique (user, system), cœurs par type, cinq processus les plus lourds, GPU (utilisation, mémoire), charge et durée d'allumage |
| Memory | Utilisée et historique, répartition (app, wired, compressed, cached, free), pression, swap, cinq processus |
| Disk | Espace par volume, lecture et écriture, cinq processus |
| Network | Débit entrant et sortant avec historique, débit par interface active |
| Sensors | Batterie (niveau, état, temps restant, santé, cycles), températures par groupe, ventilateurs, puissance |

Chaque valeur apparaît une seule fois par onglet, sur une seule ligne, sans phrase d'explication. Les processus sont en lecture seule.

États conçus : chargement, normal, partiel (mesure absente), contenu gardé après échec, hors ligne sans contenu, extension coupée, extension arrêtée après plantages.

## 7. Livraison

- `scripts/release/build-vitals-helper.sh` construit le binaire universel arm64 et x86_64, sur le modèle de `build-computer-helper.sh`.
- `build-mac-app.sh --vitals-helper` et `xcode-stamp-info.sh` le copient dans `Contents/Helpers`, comme fichier neuf. Une publication sans lui échoue.
- `sign-mac-app.sh` le signe avant l'app, avec l'identifiant `com.ultra.fondation.vitals`, le hardened runtime et aucun entitlement.
- `release.yml`, `local-release.sh`, `compat-matrix.yml` et `ci.yml` reçoivent l'étape correspondante.
- Les capteurs x86_64 restent non vérifiés sur un Mac Intel, comme dans Vitals.

## 8. Confidentialité et sécurité

- Rien ne quitte le Mac sauf vers les appareils appairés de l'utilisateur, par les routes et le jeton existants.
- Un appareil appairé voit les noms des processus. L'appairage donne déjà le contrôle complet du Mac : aucune permission nouvelle.
- Aucun accès réseau, aucune écriture sur disque, aucune invite système.
- Les processus de root restent invisibles, comme dans Vitals.

## 9. Risques

| Risque | Réponse |
|---|---|
| Températures, ventilateurs et fréquences utilisent des API privées d'Apple | Lecture seule ; si elles disparaissent, leurs sections disparaissent aussi |
| Deux copies du code de mesure | `UPSTREAM.md` fixe le commit ; un correctif part de Vitals, puis la copie est refaite. Extraire un paquet commun seulement si la copie change souvent |
| Un écran resté ouvert consomme en continu | Actualisation limitée à l'écran visible ; coût CPU mesuré avant la fin |
| Doublon avec `resource_telemetry` et `host_pressure` | Ils restent en place : ils servent les diagnostics du daemon et les alertes. Aucun regroupement ici |

## 10. Vérification

- **Programme** : tests des échantillonneurs repris de Vitals avec faux lecteurs, construction de l'écran sur fixtures (Mac complet, sans batterie, sans SMC, première lecture), taille d'une réponse, arrêt à la fin de stdin.
- **Rust** : manifeste, nouveaux composants avec fixtures partagées avec Swift, enregistrement avec et sans binaire, refus de `PATH`, trois plantages puis arrêt, arrêt sur inactivité.
- **FondationKit** : décodage, création et retrait des surfaces, actualisation avec horloge injectée (pause, pas de demandes simultanées, contenu gardé, espacement), onglet conservé.
- **Écrans** : captures Mac, iPhone et iPad en clair et en sombre, grande taille de texte, chaque état de la section 6, contrôle de la charte.
- **Bout en bout** : un scénario ouvre l'écran sur le Mac et l'iPhone, vérifie qu'une valeur change, coupe l'extension, vérifie que les entrées disparaissent.
- **Mesures** : comparaison CPU et mémoire avec `top` et `vm_stat`, CPU et mémoire du programme écran ouvert, arrêt après fermeture. Objectif : moins de 2 % d'un cœur et moins de 60 Mo. Les budgets de `perf-budgets.toml` ne changent pas.
- **App signée** : le programme démarre depuis l'app signée et `codesign --verify --deep --strict` passe.

## 11. Ordre de réalisation

1. Composants, `icon` et `refresh_s`, côté Rust et Swift.
2. Surfaces créées depuis le manifeste et actualisation, vérifiées avec l'extension de test Echo.
3. Programme `fondation-vitals` et son écran.
4. Enregistrement dans le daemon, construction, signature, CI.
5. Bout en bout, mesures, captures, `CHANGELOG.md`.

Chaque étape laisse l'app utilisable et peut être livrée seule.
