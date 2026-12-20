# Fondation Mac et iOS : revue de design (2026-12-18)

Revue en lecture seule du design des apps Fondation : Mac (`apple/Apps/FondationMac`), iPhone et iPad (`apple/Apps/FondationMobile`), vues partagées (`apple/Packages/FondationKit`). Branche `feat/bots`, travail non commité compris. Aucun fichier existant modifié.

But fixé par le mainteneur : le produit le plus fini possible, qui fait exactement ce qu'il fait aujourd'hui. Aucune fonction retirée. Priorité ajoutée en cours de revue : l'app iOS doit avoir des parcours bien conçus, une connexion stable, des animations fluides, une sensation premium et tenir sur un réseau mobile faible. La section « Parcours iOS » y répond et ses constats pèsent lourd dans le top 15.

Ce document ne répète pas les bugs des audits du 17 décembre (`docs/audits/2026-12-17-ui-audit-ios.md` et `-mac.md`). Il juge la structure, la hiérarchie, le vocabulaire, les états, les menus et la finition. Il suit les décisions déjà prises dans `docs/ui-simplification/PLAN.md` (mode simple, 6 + 4 sections de réglages, « chat », « Computers », « Changes », « Preview ») et dans `docs/bots/SPEC.md` (design v4 des bots).

Sources :
- Code SwiftUI lu fichier par fichier pour les bots, les menus, le composer, les panneaux, les Live Activities, les notifications et l'appairage.
- Captures des derniers E2E réels : `design/e2e/2026-12-17-nightly-final/shots/` (Mac et iPhone, états de référence approval, error, running, question, plan, markdown), `design/e2e/2026-12-18-pairing/shots/`.
- Preuves visuelles des bots : `docs/bots/proofs/` (v4-mac, v4-iphone, mac-redesign, mobile-redesign, today-*), et captures des réglages `docs/ui-simplification/captures/lot2/`.

Remarque sur les preuves : toutes les captures `mac-ref-*.png` de la nuit du 17 (approval, error, markdown, plan, question, running, settings) et `mac-A2-paired.png` du 18 font 500 x 500 et sont blanches (5 365 octets). Le banc ne capture pas ces états sur Mac. Les constats Mac sur ces états viennent du code et des autres captures. À corriger dans le banc pour que la prochaine revue ait des preuves.

Notation : **P1** change nettement la sensation du produit, **P2** finition visible, **P3** détail. Effort **S** (moins d'une journée), **M** (quelques jours), **L** (une semaine ou plus).

---

## 1. Résumé

Fondation a déjà beaucoup de bonnes fondations : un cache hors ligne avec squelette de fil, une file d'envoi hors ligne, des délais de grâce pour ne pas faire clignoter les alertes de connexion, un vocabulaire d'haptiques et d'animations (`Haptics`, `MobileMotion`), des composants communs (`FondationUI.swift`), une carte d'approbation de bot propre, une page Today soignée sur iPhone. Le problème n'est pas l'absence de briques, c'est leur dispersion.

Cinq causes reviennent partout :

1. **Une même idée a plusieurs visages.** Quatre cartes d'approbation avec quatre jeux de verbes (Approve / Decline, Allow once / Allow session / Decline, Go / Not now, Approve / Deny). Cinq vocabulaires d'état (Waiting, Needs you, Needs your OK, Needs your answer, Needs attention). Cinq signaux de connexion sur iOS avec trois délais différents. Deux ambres, un rose, un vert, un bleu et un marron pour dire « attention ».
2. **Les surfaces vivantes sont rangées comme des réglages.** Sur Mac et iPhone, l'écran du bot, son journal et son Today sont sous Réglages > More, à trois niveaux. Sur iPad ils sont dans un contrôle segmenté. Trois architectures pour la même fonction.
3. **L'état « il a besoin de toi » ne se voit pas assez.** Dans la barre latérale Mac, un fil en attente d'approbation dit « Waiting » en gris. Le composer ne change pas. La Live Activity d'un tour n'a aucune action.
4. **La densité est mal répartie.** Une ligne de fil Mac prend 88 pt pour trois lignes dont une répète « MacBook Pro M5 Max » partout ; le panneau droit ouvre 540 pt vides (« No changes ») ; l'en-tête de la liste iPhone porte cinq icônes.
5. **Les moments clés de l'iPhone manquent de finition premium.** Haptiques définies mais peu appliquées aux gestes forts (envoyer, approuver, arrêter, tour fini), retour dans l'app qui ramène à l'accueil au lieu du fil en cours, approbation depuis une notification sans aperçu riche ni confirmation.

La bonne nouvelle : presque tout se règle en unifiant des composants qui existent déjà (`BotApprovalCard`, `FInlineError`, `FPill`, `StatusCapsule`, `MobileMotion`, `Haptics`) et en déplaçant des vues, sans rien retirer.

---

## 2. Top 15 des changements, classés par effet sur la sensation du produit

| # | Changement | Priorité | Effort |
|---|---|---|---|
| 1 | iOS : un seul modèle de connexion visible (trois niveaux, mêmes délais, un seul endroit) et un état par message envoyé (envoi, en attente, échec, réessayer) | P1 | M |
| 2 | Page d'un bot : Today, Screen et Journal sortent des réglages et deviennent des onglets de la page, même structure sur Mac, iPhone et iPad | P1 | M |
| 3 | Une seule carte d'approbation et un seul jeu de verbes partout : fil, bot, Today, notification, Live Activity | P1 | M |
| 4 | iOS : approuver depuis une notification avec aperçu riche, confirmation visible et réessai sur réseau faible | P1 | M |
| 5 | Un seul vocabulaire d'état et une seule couleur « Needs you » pour fils, bots, Live Activities et notifications | P1 | M |
| 6 | Suivi d'un long tour : ligne d'état vivante au-dessus du composer (étape, durée, Stop) et Live Activity du tour avec Stop et Approve | P1 | M |
| 7 | Erreurs d'abord humaines : titre clair, cause en une ligne, Retry en bouton, JSON brut derrière « Details » | P1 | S |
| 8 | Mode de permission toujours visible dans le composer (puce bouclier), sur les deux plateformes | P1 | S |
| 9 | iOS : retour au bon endroit au réveil, liste Chats sans croix, en-tête allégé, bande « Your bots » repliée quand vide | P1 | M |
| 10 | Barre latérale Mac : fils sur deux lignes (52 pt au lieu de 88), machine affichée seulement s'il y en a plusieurs, statut en couleur | P1 | S |
| 11 | Réglages d'un bot : fin du tiroir « More », sections nommées, Pause dans l'en-tête de la page | P1 | S |
| 12 | iOS premium : haptiques sur chaque geste fort, transitions zoom et ressorts partout, matériaux cohérents, Reduce Motion respecté | P2 | M |
| 13 | Menus : menu « Bots » dans la barre de menus Mac, section Bots dans la palette, menus contextuels regroupés, menu « … » du fil iOS complet | P2 | M |
| 14 | Identité des bots lisible : teintes distinctes, emoji choisi enfin dessiné, même visage partout | P2 | M |
| 15 | Création d'un bot en deux étapes et configuration guidée de Telegram et iMessage | P2 | M |

Détail de chaque point dans les sections qui suivent (renvois entre crochets, par exemple [IOS-1]).

---

## 3. Parcours iOS

Chaque parcours est décrit de bout en bout, avec ses frictions, ses états manquants, la qualité des animations et les touches premium à ajouter. Les fichiers cités sont dans `apple/Apps/FondationMobile/Sources` sauf mention.

### Modèle commun à tous les parcours : la connexion [IOS-1] (P1, M)

**Aujourd'hui.** Cinq signaux de connexion coexistent, chacun avec son délai et sa forme :
- pastille « Reconnecting » ou « Offline » à côté du titre de la liste après 3 s (`MobileScreensConnectionNotice.swift:115`) ;
- capsule « <machine> is reconnecting » au-dessus du composer après 3 s (`MobileBanners.swift:5`) ;
- pastille « Connecting to <machine>… » puis « Reconnecting… 0:12 », puis carte « Can't reach <machine> » après 15 s (`MobileThreadConnectionStatus.swift:6`) ;
- écran plein « <env> is unavailable » pour terminal, revue, aperçu (`MobileScreensConnectionNotice.swift:4`) ;
- écran « 127.0.0.1 is switched off » avec Turn on / Connections (capture `2026-12-18-pairing/shots/ios-E6-second-mac.png`).

Sur réseau mobile faible, l'utilisateur voit donc des signaux différents selon l'écran, avec des mots différents (connecting, reconnecting, offline, unavailable, switched off, can't reach) et des délais différents (150 ms, 3 s, 15 s).

**Pourquoi c'est important.** La confiance dans une app qui pilote un Mac à distance se joue sur ce point. Un état unique et prévisible donne l'impression de solidité, même quand le réseau ne l'est pas.

**Proposition.** Un seul modèle `ConnectionPresence` dans FondationKit, lu par tous les écrans, avec trois niveaux et un seul endroit d'affichage par contexte :

| Niveau | Quand | Où et comment | Mot |
|---|---|---|---|
| Calme | coupure de moins de 3 s, retour au premier plan | rien ; le contenu en cache reste interactif | aucun |
| Reconnexion | 3 à 20 s | une seule capsule verre de 28 pt au-dessus du composer (fil) ou sous le titre (listes), point ambre pulsé à 1 Hz, symbole `arrow.triangle.2.circlepath`, minuteur `0:12` en chiffres tabulaires | « Reconnecting to <Mac> » |
| Hors ligne | plus de 20 s, ou appareil sans réseau (`NWPathMonitor`) | la capsule s'étire en carte (même composant, animation `MobileMotion.spring`), cause en une ligne, boutons Retry et Computers | « <Mac> is offline » ou « This iPhone is offline » |

Règles : le nom affiché est toujours le nom du Mac (`environmentLabel`), jamais une adresse IP ; les écrans plein (terminal, aperçu) gardent leur page mais réutilisent la même carte ; « switched off » devient « Paused in Fondation » avec le bouton « Resume » (c'est ce que fait Turn on). L'écran du fil ne bloque jamais : la transcription en cache reste lisible et le composer reste utilisable (file d'envoi).

### Ouvrir l'app à froid (P1, S)

**Aujourd'hui.** L'accueil est un écran « nouveau chat » (marque, salutation serif « Evening, how are things? », sélecteur de projet, composer), capture `ios-G3-home.png`. Les notifications et liens poussent leur écran par-dessus (`MobileLaunchRoute.swift:5`). Bon point : le squelette de fil n'apparaît qu'après 150 ms et la transcription en cache s'affiche tout de suite.

**Frictions.**
- Pas d'indication de l'état du Mac sur l'accueil avant d'avoir tapé : l'utilisateur écrit, puis découvre que le Mac est hors ligne.
- La ligne de contexte « Current checkout · main · Full access » est en 17 pt gris, au même poids que le placeholder : elle se lit comme du texte décoratif.
- Aucun signe sur l'accueil qu'un fil attend une réponse ou qu'un tour tourne.

**Proposition.**
- Sous la marque, une ligne d'état discrète (`.footnote`, secondaire) : « MacBook Pro · Connected » avec un point vert de 6 pt, ou la capsule du niveau Reconnexion ci-dessus.
- Si un fil attend l'utilisateur ou si un tour tourne, une carte « Continue » au-dessus du composer (verre, 56 pt, avatar du projet, titre du fil, statut « Needs you » ambre ou « Working · 2m » avec indicateur), qui ouvre le fil avec la transition zoom existante (`MobileZoomTransitions.swift`).
- Ligne de contexte en puces (`FPill`, 28 pt de haut, 13 pt medium) : `folder` Current checkout, `arrow.triangle.branch` main, `checkmark.shield` ou `exclamationmark.shield` pour le mode (voir [THR-3]).

### Revenir dans l'app (à chaud, après l'arrière-plan) (P1, S)

**Aujourd'hui.** Après plus de 10 minutes en arrière-plan, l'app revient à l'écran d'ouverture, « New chat » par défaut (`MobileLaunchRoute.swift:7`, réglage « Open on launch »).

**Friction.** L'utilisateur qui lisait un fil en cours, ou qui a lancé un long tour, revient sur un écran vide. C'est le parcours le plus fréquent d'une app de suivi d'agents.

**Proposition.** Garder le réglage, mais ajouter une règle prioritaire : si le dernier fil ouvert a un tour en cours ou attend l'utilisateur, revenir sur ce fil quel que soit le réglage. Au retour, rejouer l'état sans saut : la transcription en cache reste, les nouveaux messages arrivent avec l'insertion animée habituelle, et une capsule « 3 new messages » (verre, 28 pt, `arrow.down`) apparaît si l'utilisateur n'est pas en bas.

### Lire un fil (P2, S)

**Aujourd'hui.** Bonne base : Dynamic Type appliqué au fil (capture `ios-G1-AX5.png`), blocs de code avec copie et retour à la ligne, en-tête qui floute sous le défilement.

**Frictions.**
- Sous chaque réponse, quatre glyphes sans libellé (copier, partager, `Y` de branche, haut-parleur) en gris faible, puis l'heure. Le `Y` ne se comprend pas.
- Le menu « … » de l'en-tête ne contient que Files, Terminal et Git (voir [NAV-6]) : pour renommer, épingler ou archiver le fil ouvert, il faut revenir à la liste.

**Proposition.**
- Rangée d'actions : `doc.on.doc`, `square.and.arrow.up`, `arrow.triangle.branch` (fork), `speaker.wave.2`, 44 pt de zone tactile, 17 pt de glyphe, opacité 0.6 au repos ; appui long sur la bulle pour le menu complet (Copy, Share, Fork from here, Read aloud, Quote).
- Menu « … » complet, voir [NAV-6].

### Envoyer un message [IOS-2] (P1, M)

**Aujourd'hui.** Hors ligne, le message part dans la file (« Will send when connected », crayon et croix, `MobileThreadB1Outbox.swift:158`) et une ligne « Sending… » existe. Un refus du démon passe par une alerte « Message not sent » (`MobileShell.swift:423`).

**Frictions.**
- En ligne mais lent (3G, tunnel relais), rien ne dit que le message est parti : la bulle apparaît, puis rien jusqu'à la réponse.
- Un échec arrive en alerte modale, détachée du message. L'utilisateur ne sait pas quel message a échoué s'il en a envoyé deux.
- L'envoi n'a pas de retour haptique dédié.

**Proposition.** Un état par bulle utilisateur, dans le pied de la bulle (`.caption2`, 11 pt, secondaire), comme Messages :

| État | Pied de bulle | Visuel |
|---|---|---|
| Envoi (plus de 600 ms) | « Sending… » | bulle à 0.7 d'opacité, `ProgressView` de 10 pt |
| En file (hors ligne) | « Will send when connected » | symbole `clock`, crayon et croix gardés |
| Remis | heure | opacité 1, transition `.opacity` 0.18 s |
| Échec | « Not sent · Tap to retry » en rouge système | `exclamationmark.circle.fill` rouge à droite de la bulle ; tap : Retry, Edit, Delete |

Haptique `Haptics.confirm()` à l'envoi, `Haptics.error()` à l'échec. L'alerte « Message not sent » reste pour les refus qui demandent une décision (mode refusé par exemple), pas pour les échecs réseau.

### Dicter (P2, S)

**Aujourd'hui.** Très complet : Live Activity de dictée avec niveau et Stop, alerte micro muet, reprise après appel, dictées sauvegardées à transcrire plus tard (`MobileDictationLive.swift:8`).

**Frictions.** Les dictées sauvegardées apparaissent en bannières au-dessus de l'app, empilées avec les bannières de connexion. Sur réseau faible, une dictée « Saved, will transcribe later » ne dit pas quand elle partira.

**Proposition.** Les dictées en attente vont dans le composer, comme une pièce jointe (puce `waveform` « Dictation · 0:42 · Transcribe »), pas dans une bannière globale. Le texte « Saved, will transcribe later » devient « Saved · Transcribes when <Mac> is back ». Animation du bouton micro : `symbolEffect(.variableColor.iterative)` pendant l'écoute, `.bounce` au début et à la fin, haptique `select()` au départ et `confirm()` à l'arrêt.

### Répondre à une approbation depuis une notification [IOS-3] (P1, M)

**Aujourd'hui.** Catégories : fil « Approve / Deny », bot « Go / Not now », avec authentification (`MobileSettingsNotifications.swift:120`). La réponse part en arrière-plan ; en cas d'échec, une notification d'échec dit d'ouvrir l'app.

**Frictions.**
- Le contenu de la notification est du texte. Pour une commande `git push origin main` ou une action de bot sur une app du Mac, l'utilisateur approuve sans voir la cible.
- Verbes différents de l'app (voir [CORE-1]).
- Aucun retour en cas de succès : la notification disparaît, et l'utilisateur ne sait pas si le Mac a reçu la réponse, surtout sur réseau faible.
- Une réponse qui échoue pour cause de réseau n'est pas rejouée.

**Proposition.**
- Notification Content Extension (cible `FondationNotificationContent`) pour les catégories approbation : en-tête avec avatar du bot ou icône du projet, commande en monospace 13 pt sur fond `secondarySystemFill` coins 10, capture de l'écran avec la cible entourée pour un bot (`BotApprovalPreview` existe déjà dans FondationKit), ligne de contexte « notes-app · MacBook Pro · 2 min ago ».
- Actions avec icônes (`UNNotificationActionIcon`) : « Allow » `checkmark`, « Not now » `xmark`, et pour un fil « Allow once » en troisième.
- Après réponse, remplacer la notification (même identifiant) par une notification silencieuse « Allowed · git push » qui se retire après 4 s. En cas d'échec réseau, garder la réponse dans une petite file persistante (comme la file d'envoi), réessayer au retour du réseau, et dire « Answer will be sent when <Mac> is back ».

### Envoyer un message et suivre un long tour avec la Live Activity [IOS-4] (P1, M)

**Aujourd'hui.** Dans le fil, l'état « en cours » se résume au bouton Stop rouge du composer et à un point vert de 6 pt à côté du nom du projet (capture `ios-ref-running-light-large.png`). La Live Activity du tour montre un symbole, le titre, « Working on <env> » et un minuteur, sans aucune action (`Widgets/FondationTurnLiveActivity.swift`).

**Frictions.**
- Pendant un tour de 20 minutes, rien ne dit ce que fait l'agent maintenant sans faire défiler.
- La Live Activity ne permet ni d'arrêter le tour ni de répondre quand il passe à « Needs your answer ».
- Au passage à l'attente, la Live Activity change de mot mais ni de couleur ni d'alerte.

**Proposition.**
- Ligne d'état vivante au-dessus du composer (voir [THR-1]) : « Working · 2m 14s · Running tests » avec indicateur choisi dans les réglages, tap pour sauter à l'étape courante.
- Live Activity du tour, contenu par région :
  - compact leading : icône du projet (ou du fournisseur) 16 pt ; compact trailing : minuteur, ou point ambre plus « Needs you » ;
  - expanded leading : icône du projet 32 pt ; trailing : minuteur ; bottom : titre du fil (15 semibold), étape courante (13 secondaire), puis boutons `Button(intent:)` « Stop » (rouge, `stop.fill`) pendant le travail, ou « Allow » et « Not now » pendant une approbation ;
  - écran verrouillé : même contenu, barre de progression indéterminée fine (2 pt) en tête tant que le tour tourne ;
  - alerte (`AlertConfiguration`) au passage à « Needs you », avec haptique système.
- Couleurs : celles de [CORE-2], ambre seulement pour « Needs you ».

### Changer de Mac [IOS-5] (P2, M)

**Aujourd'hui.** L'app garde une seule connexion. On change de Mac par le titre de la liste ou par la ligne de contexte du brouillon (« Choose environment », `MobileScreensEnvironmentPicker.swift`), écran titré « Environment ».

**Frictions.** Le mot « Environment » contredit la décision « Computers » (PLAN D2). Le changement remplace toute la liste d'un coup, sans transition. Le Mac courant n'est visible qu'en sous-titre de certains écrans.

**Proposition.**
- Le titre de la liste devient un sélecteur (comme le sélecteur de compte de Mail) : « Chats » en grand titre, et dessous « MacBook Pro ⌄ » en `.subheadline` avec point d'état. Menu : un Mac par ligne avec `desktopcomputer` ou `laptopcomputer`, état, coche ; puis « Add a computer… » et « Manage computers ».
- Transition : fondu de la liste vers le squelette (0.18 s), puis vers la nouvelle liste ; haptique `select()`.
- L'écran « Environment » s'appelle « Computers » partout, en simple comme en avancé.

### Appairer un iPhone [IOS-6] (P2, S)

**Aujourd'hui.** Scanner de QR en feuille, puis, si le Mac demande une approbation, une phrase dans un cartouche en haut de l'écran : « Approve this device on your Mac. It shows the code 1234. » (`MobilePairing.swift:35`). Échec en alerte.

**Friction.** Le code, qui est l'élément de confiance de l'appairage, est noyé dans une phrase. L'attente n'a ni progression ni annulation.

**Proposition.** Écran d'appairage dédié, sur le modèle de l'appairage Apple TV :
```
+--------------------------------------+
|              (desktopcomputer)       |
|     Approve on "MacBook Pro"         |
|                                      |
|          4 8 2 7                     |   34 pt, monospacedDigit, tracking 8
|                                      |
|  The same code shows on your Mac.    |   .subheadline, secondaire
|  ( ProgressView )  Waiting…  0:42    |
|                                      |
|              [ Cancel ]              |
+--------------------------------------+
```
Succès : coche `checkmark.circle.fill` en `.bounce`, haptique `success()`, fermeture automatique après 0.8 s. Échec : message dans l'écran, bouton « Scan again ». Caméra refusée : `ContentUnavailableView` avec « Open Settings » (le bug de l'écran noir est dans l'audit iOS ; ici on parle de la forme).

### Bots sur iPhone (P1, M)

Voir aussi la section 4. Parcours type : je reçois « Ops needs you », j'ouvre, je vois ce qu'il veut faire, j'approuve, je regarde l'écran du Mac, je reviens.

**Frictions.**
- Depuis la notification, on arrive dans la conversation ; l'écran du Mac est sous Réglages > More > Screen (`MobileBotSheet.swift:4`). Trois taps et une feuille pour voir ce que fait le bot.
- La bande « Your bots » est la seule entrée des bots sur iPhone (`MobileBotsStrip.swift:6`) ; vide, elle occupe environ 150 pt avec un seul rond « New bot » (capture `ios-F3-swipe.png`).
- Les cartes Today ont des haptiques et un Undo de 5 s (très bien) ; la carte d'approbation dans la conversation n'en a pas.

**Proposition.** Voir [BOT-1] (onglets dans la page), [BOT-9] (bande repliée), haptique `confirm()` sur Go et `warning()` sur Not now.

### Finition premium transversale [IOS-7] (P2, M)

**Aujourd'hui.** Les briques existent : `Haptics` (tap, select, confirm, success, warning, error, avec interrupteur dans Réglages), `MobileMotion` (snappy 0.28, spring 0.3 bounce 0.12, bounce 0.35, fade 0.18, Reduce Motion pris en compte), transitions zoom. Mais l'application est inégale : une quinzaine d'appels passent par `Haptics`, une vingtaine d'autres appellent directement `sensoryFeedback` ou les générateurs UIKit, et les gestes les plus forts (envoyer, approuver, arrêter, fin de tour) n'ont pas de retour cohérent.

**Proposition.** Une table de référence, appliquée partout et testée :

| Moment | Haptique | Animation |
|---|---|---|
| Envoyer | `confirm()` | bulle qui monte du composer, `MobileMotion.spring` |
| Stop | `confirm()` | bouton Stop vers Send, `contentTransition(.symbolEffect(.replace))` |
| Approve / Allow | `success()` | carte qui se replie en ligne grise, `.snappy` |
| Not now / Decline | `warning()` | idem |
| Tour fini (app au premier plan) | `success()` léger, une seule fois | ligne d'état qui se fond en « Worked for 2m » |
| Échec | `error()` | carte d'erreur qui entre en `.move(edge: .bottom)` + opacité |
| Changer d'onglet, de segment, de Mac | `select()` | `.fade` |
| Swipe complet | `confirm()` | système |

Matériaux : verre (`fondationGlass`) pour ce qui flotte (barres, composer, capsules d'état, Live Activity), fond plein pour le contenu (cartes du fil, listes). Aujourd'hui la carte d'approbation iOS est pleine et la capsule de connexion en verre, ce qui est juste ; garder cette règle et l'écrire dans `FondationUI.swift`.

Typographie : la serif de marque (titres « Chats », salutation) est un bon signe distinctif. La garder pour la salutation et les grands titres de page seulement, et l'appliquer aussi sur Mac aux mêmes endroits (accueil, titre des pages principales), pour que la marque se reconnaisse d'un appareil à l'autre.

---

## 4. Bots

### [BOT-1] Les surfaces vivantes du bot sont rangées dans ses réglages (P1, M)

**Constat.** Mac et iPhone (design v4) : la page d'un bot est sa conversation ; l'engrenage ouvre une feuille de réglages ; Today, Screen et Journal sont sous More, à côté de Persona et Limits (`BotSettingsSheet.swift:13` et `:296`, `MobileBotSheet.swift:4`). iPad : grand titre et segmenté Today · Chat · Screen · Journal (`MobileBotPage.swift:4`). Trois architectures pour la même chose. Sur Mac, la feuille fait 560 x 640 pt fixes et cache la conversation : on ne peut pas regarder l'écran du bot en lui parlant.

**Pourquoi.** Screen et Journal sont la preuve de ce que fait un agent qui contrôle le Mac. Les mettre sous « More » les traite comme des options. C'est aussi ce que le mainteneur regarde le plus souvent après une notification.

**Proposition.** Même structure partout : la conversation au centre, les surfaces vivantes à côté (Mac, iPad) ou en segments (iPhone), les réglages à part.

Mac :
```
+-- barre latérale --+-- en-tête -------------------------------------------------+
| Bots               | (face) Ops   Needs you        [Pause] [Today|Screen|Journal] (gear) |
|  (face) Ops    (o) +---------------------------------------+---------------------+
|  (face) Scout      | conversation (fil maison)             | inspecteur droit    |
|  + New bot         | carte d'approbation dans le fil       | Today / Screen /    |
|                    |                                       | Journal (360 pt)    |
|                    | composer                              |                     |
+--------------------+---------------------------------------+---------------------+
```
- Inspecteur : le panneau droit existant (même mécanique que Changes / Terminal), 360 pt mini, segmenté natif `Picker(.segmented)` dans l'en-tête ; raccourcis ⌥⌘1, ⌥⌘2, ⌥⌘3. Badge du nombre « Needs you » sur Today.
- La feuille de réglages ne garde que les réglages (voir [BOT-2]).
- `BotTab` (`BotPage.swift:15`) garde ses cas ; seul le lieu d'affichage change.

iPhone : sous l'en-tête fin de `MobileBotPhonePage`, un segmenté compact de 32 pt « Chat · Today · Screen · Journal » qui se masque au défilement vers le bas et revient au défilement vers le haut (comme la barre d'outils de Safari). Today porte le badge. iPad garde son grand titre et passe au même ordre (Chat en premier, car la page s'ouvre sur la conversation).

### [BOT-2] « More » est un tiroir (P1, S)

**Constat.** Première page de la feuille : Can use, Checks in, puis More. More contient 15 entrées à plat en 5 groupes non titrés : Pause, Engine, Approvals, Workspace, Channels, Limits, Team, Persona, Memory, Scheduled tasks, Today, Screen, Journal, Stop all bots, Delete bot (`BotSettingsSheet.swift:280`). Pause, action quotidienne, est sous More.

**Proposition.** Réglages titrés, sans tiroir, Pause et Resume dans l'en-tête de la page :
```
Settings · Ops
  (face 52)  Ops                     (renommer en place)
             Claude · Opus 5.5

  What it can do
    Autonomy          Ask before every action    >
    Can use           Mail, Notes · 1 folder     >
    Limits            30 min · 300 actions       >

  When it speaks first
    Checks in         Every 30 min               >
    Scheduled tasks   2                          >

  Who it is
    Engine            Claude · Opus 5.5          >
    Persona                                      >
    Memory            MEMORY.md · USER.md        >

  Where it lives
    Channels          Telegram · iMessage        >
    Team              2 bots                     >
    Workspace         This Mac                   >

  Stop all bots                                     (action)
  Delete bot                                        (rouge)
```
Titres de section en `FSectionHeader`. Chaque ligne a une valeur à droite (aujourd'hui plusieurs disent `nil`). La feuille Mac passe à une hauteur libre avec un maximum de 720 pt et défile.

### [BOT-3] Le vocabulaire des bots change d'un écran à l'autre (P1, S)

| Concept | Mots vus | Mot unique proposé |
|---|---|---|
| Mode Supervisé / Auto / Full access | Mode (création), Autonomy (profil), Approvals (More) | **Autonomy**, valeurs « Ask first », « Auto », « Full access » |
| Proactif | Proactive, Checks in, Check in on its own, On its own, ✦ | **Checks in** (réglage) et le badge **✦ Proactive** (messages) |
| Apps et dossiers autorisés | Allowed apps, Apps & folders, Can use | **Can use** |
| Conversation | Conversation (Mac), Chat (iPhone, iPad) | **Chat** |
| Garder une mémoire proposée | Remember (Mac), Keep (iPhone) | **Remember** |
| Accepter une approbation | Approve (Today), Go (carte, notification) | voir [CORE-1] |
| Statut | Needs you, Needs your OK, Needs attention, Sleeping, Idle | voir [CORE-2] |

À poser dans `BotPageText.swift` (FondationKit) et lire sur les deux plateformes.

### [BOT-4] Tous les bots ont le même visage (P2, M)

**Constat.** `BotAvatar` dessine la même mascotte sur une teinte tirée de l'identifiant parmi huit teintes très sombres (`#2E3B33`, `#283240`… `BotAvatar.swift:15`). Dans la barre latérale v4 (capture `docs/bots/proofs/v4-mac/settings-sheet.png`), Ops, Scout, Notes et Desk sont quatre ronds gris identiques. La feuille de création demande un emoji (« An emoji, shown next to its name », `MobileNewBotSheet.swift:51`) que le design v4 ne dessine plus.

**Pourquoi.** Avec plusieurs bots, on reconnaît d'abord une forme et une couleur, pas un nom. Et demander un emoji qui n'apparaît jamais est une promesse non tenue.

**Proposition.** Garder la mascotte (identité de la marque) et :
- huit teintes plus distinctes, même luminosité pour rester lisibles en clair et sombre (OKLCH L 0.42, C 0.09, teintes espacées de 45°) ;
- l'emoji choisi en pastille de 40 % du diamètre en bas à droite (fond `systemBackground`, contour 1.5 pt), partout où l'avatar fait 22 pt ou plus ;
- à la création, un choix de teinte (8 ronds) à côté du champ emoji.

### [BOT-5] Barre latérale et menu contextuel des bots (P2, S)

**Constat.** Section « Bots » au-dessus des projets, ligne de 32 pt, face 22 pt, nom, mot de statut (`BotsSidebarSection.swift`). Clic droit : Pause ou Resume, puis Open (Open en second, contrairement à la convention macOS).

**Proposition.** Menu contextuel d'un bot :
```
Open
Open in New Window
--------------------
Today                ⌥⌘1
Screen               ⌥⌘2
Journal              ⌥⌘3
--------------------
Pause  (ou Resume)
Settings…            ⇧⌘,
--------------------
Rename…
Delete Bot…          (rouge)
```
En-tête de section : « Bots » plus un bouton `ellipsis` au survol (Stop all bots, New bot, Team room). Quand tout est arrêté, la ligne d'en-tête « All stopped · Resume » devient une puce rouge `FPill(tone: .danger)` avec `stop.circle`.

### [BOT-6] Barre de menus des bots (P2, M)

**Constat.** `MenuBarExtra` en style `.menu` avec des lignes texte « Ops: Needs you », « No bot is using the screen », Stop all, New bot…, Open Fondation (`BotsMenuBar.swift`). L'icône ne change que pour l'arrêt global : un bot qui attend ne se voit pas dans la barre de menus.

**Proposition.**
- Icône : marque Fondation en template ; point ambre de 5 pt en haut à droite quand un bot attend ; marque animée (`symbolEffect(.pulse)` si l'icône devient un symbole, sinon alternance d'opacité 1 / 0.6 toutes les 1.2 s) quand un bot travaille ; `stop.circle` quand tout est arrêté (garder).
- Contenu :
```
Ops                      Needs you   >   Open · Today · Screen · Pause
Scout                    Working     >   ...
Notes                    Sleeping    >
-----------------------------------
Scout is using the screen
-----------------------------------
Stop All Bots            ⌃⌥⌘.
-----------------------------------
New Bot…
Open Fondation
```
Chaque bot en sous-menu (`Menu`) avec son avatar 16 pt en `Label`. Le raccourci global affiché comme raccourci du menu, pas en ligne de texte à part.

### [BOT-7] Today : couleurs et densité (P2, S)

**Constat.** Today utilise un rose fixe `#DB2777` pour la marque proactive et les boutons (Approve, Remember, Done en rose sur Mac, capture `today-mac-app-dark.png`), alors que le design v4 se dit monochrome avec l'ambre réservé à « Needs you ». Deux ambres coexistent (`BotStyle.amber` `#D9A441`, `BotProactiveStyle.amber` `#F59E0B`). Sur Mac, la colonne Today fait 770 pt alignée à gauche dans une fenêtre de 1 870 pt.

**Proposition.** Boutons primaires en style prominent du thème (comme partout), ✦ en couleur secondaire (`.secondary`) dans le texte et en rose seulement dans le badge « ✦ Proactive », un seul ambre (voir section 9). Dans l'inspecteur de [BOT-1], Today tient dans 360 à 420 pt : les quatre tuiles « Coming up » passent en grille 2 x 2.

### [BOT-8] Création d'un bot (P2, M)

**Constat.** Feuille unique de 560 pt (Mac) : 4 modèles, Name, Avatar (champ texte « Emoji »), Provider, Model, Mode, Persona (texte long), Allowed apps, Proactive, Create (`NewBotSheet.swift:154`). Les résumés de modèles montrent des identifiants (« com.apple.iphonesimulator », capture `docs/bots/proofs/p1/mac-new-bot.png`). Les permissions macOS passent avant, dans une autre feuille. Les canaux ne sont pas proposés.

**Proposition.** Deux étapes dans la même feuille, plus une étape facultative :
1. **Choose a starting point** : 4 grandes cartes (mascotte teintée, titre, une phrase humaine, icônes des apps réelles via `MacBotApps.icon`, ✦ si proactif). Pas d'identifiant de bundle.
2. **Make it yours** : nom ; visage (8 teintes et emoji) ; une ligne « Engine · Claude · Opus 5.5 · Change » repliée ; Autonomy en trois cartes radio avec leur phrase (`BotMode.sentence`) ; Can use en puces d'icônes d'apps avec un bouton `plus` ; « Checks in » en interrupteur avec son résumé ; Persona sous « Customize persona » replié.
3. **Reach it from** (facultatif, « Skip ») : Telegram, iMessage, avec le guide de [BOT-10].

Les permissions macOS deviennent l'étape 0 seulement si elles manquent, dans la même feuille (indicateur d'étapes en haut : points de 6 pt). Bouton final « Create Ops ». Même structure sur iPhone (`MobileNewBotSheet.swift`), en `NavigationStack` dans la feuille.

### [BOT-9] Bande « Your bots » sur iPhone (P3, S)

**Constat.** Toujours affichée, 58 pt de visage, titre en capitales espacées (« YOUR BOTS ») alors que les autres sections de la même liste sont en casse normale (« Pinned », « Chats », « Projects »).

**Proposition.** Sans bot : une seule ligne de liste « Bots » avec `plus` « New bot » (44 pt). Avec bots : bande actuelle, titre en casse normale comme les autres sections (`FSectionHeader`), anneau ambre gardé.

### [BOT-10] Canaux Telegram et iMessage (P2, M)

**Constat.** Formulaires corrects mais bruts : champ de jeton, liste d'identifiants Telegram numériques, « Recent unknown senders » avec Allow, prérequis iMessage en phrases (Full Disk Access, Automation), « Send test message » en bas (`MobileBotChannels.swift`, `BotChannelsSettings.swift`).

**Proposition.** Une carte par canal avec un en-tête d'état et un guide numéroté qui se coche tout seul :
```
Telegram                                  ● Connected
  1  Create a bot with @BotFather          ✓   (lien)
  2  Paste its token                       ✓   Token saved
  3  Message your bot, then allow yourself ✓   Alex (@alex)
  [ Send test message ]
  Allowed people   Alex                     >
  Ignored          3 messages from unknown senders
```
iMessage : même carte, prérequis en lignes avec coche verte ou bouton « Open Settings on the Mac ». Les identifiants numériques passent en sous-titre, le nom d'abord. Même composant sur Mac et iOS.

### [BOT-11] Écran du bot (P2, S)

**Constat.** Dernière capture, rafraîchie par long-poll, « Captured 14:03:22 », cible entourée, « Take control » (`MobileBotScreenTab.swift`, `BotScreenTab.swift`). Pas de zoom plein écran sur iPhone (audit).

**Proposition.** Puce de fraîcheur en haut à gauche de l'image : « Live » (point vert) si moins de 5 s, « 12 s ago » (gris) sinon, « Paused » si le bot est en pause. Ligne sous l'image : « Ops is using the screen » ou « Waiting for the screen (Scout has it) ». « Take control » en bouton bordé avec `hand.raised`, à côté de « Pause ».

---

## 5. Navigation et menus

### [NAV-1] Barre latérale Mac : densité et statut (P1, S)

**Constat.** Chaque fil fait 88 pt sur trois lignes : projet et heure, titre, machine (« MacBook Pro M5 Max ») avec une lettre de 8 pt dans un carré (R, M, T : initiale du fournisseur). Sur un écran de 1000 pt, 9 fils visibles (captures `mac-A5-first-thread.png`, `mac-C1-fail-*.png`). Un fil en attente d'approbation dit « Waiting » en gris avec un cercle pointillé, au même poids que « 4m ».

**Proposition.**
- Deux lignes, 52 pt : ligne 1 titre (13 pt medium) et heure ou statut à droite ; ligne 2 projet (icône 12 pt et nom, 11.5 pt secondaire). La machine n'apparaît que si plusieurs machines sont connectées, en suffixe « · Studio ». L'initiale du fournisseur devient le logo du fournisseur 12 pt (les SVG Claude et Codex existent, `AccountProviderStyle.swift`), ou disparaît en mode simple.
- Statut à droite, mêmes mots et couleurs que [CORE-2] : « Needs you » ambre gras avec point, « Working » avec l'indicateur choisi, « Failed » rouge, « Done » vert discret.
- Résultat : environ 17 fils visibles au lieu de 9.

### [NAV-2] Menu contextuel d'un fil sur Mac (P2, S)

**Constat.** En mode avancé, environ 22 entrées dans un menu plat, chacune répète « thread » (« Pin thread », « Rename thread », « Archive thread »), alors que l'interface dit « chat » (PLAN D1) (`FondationMacApp.swift:4060` à `:4112`).

**Proposition.**
```
Open in New Window
Find in Chat                ⌘F
--------------------------------
Pin                          (ou Unpin)
Mark as Unread
Snooze                    >  presets…
Settle                       (avancé)
--------------------------------
Rename…
Regenerate Title
Move to Project…
Organize                  >  groupes
--------------------------------
Continue on Another Mac…
Share with Guest…            (avancé)
Turn into Project            (avancé)
New Chat on <branch>
--------------------------------
Copy                      >  Link · Path · Branch · Transcript · ID
Advanced                  >  Auto-settle · Backup · Filter by project · Project settings
--------------------------------
Archive
Delete…                      (rouge)
```
Mots sans « thread », casse titre macOS, icônes gardées. Même structure sur iPhone pour le menu d'appui long avancé (il a déjà un sous-menu More).

### [NAV-3] Barre de menus Mac (P2, M)

**Constat.** File : New Thread, New Local Thread, New Thread Without Project, Add Project…, New Bot… ; Go ; Thread ; View (`ShellCommands.swift:186`). Pas de menu pour les bots, rien pour le composer (modèle, mode), « Thread » alors que l'UI dit « chat ».

**Proposition.**
```
File     New Chat ⌘N · New Chat Without Project · New Local Chat · New Window
         --- Add Project… · New Bot… · --- Close ⌘W
Edit     (système) + Find in Chat ⌘F
View     Sidebar · Right Panel · Changes · Files · Terminal · Preview · ---
         Theme > · Appearance > · Enter Full Screen
Go       Command Palette ⌘K · Go to File ⌘P · Search Project ⇧⌘F · ---
         Back · Forward · Previous Chat · Next Chat · ---
         Pull Requests · Issues · Usage · Health
Chat     Send · Stop ⌘. · --- Model… ⇧⌘M · Autonomy > · --- Pin · Rename… ·
         Archive · Copy Link · --- Undo Last Turn
Bots     (un bot par ligne, avec état) · --- Today · Screen · Journal (bot courant) ·
         Pause · --- Stop All Bots ⌃⌥⌘. · New Bot…
Window   (système)
Help     Keyboard Shortcuts · Welcome · Report an Issue
```
Menu Bots affiché dès qu'un bot existe, comme la section de la barre latérale.

### [NAV-4] Palette de commandes Mac (P2, S)

**Constat.** Une section « Actions » de 18 entrées à plat, puis Projects, Recent Threads, Settings (`FondationMacApp.swift:3557`). Rien sur les bots. Icônes sans rapport : Health avec l'icône Usage, thème avec une étoile, apparence avec un éclair, Workflows avec l'icône Issues.

**Proposition.** Sections « Suggested » (3 entrées selon le contexte : fil ouvert, bot qui attend), « Create » (New chat, New chat in…, New bot, Add project), « Go to » (Pull requests, Issues, Usage, Health, Settings), « Bots » (Open <bot>, Stop all bots, Resume), « Chats », « Projects », « View » (Theme, Appearance). Icônes SF : New chat `square.and.pencil`, Health `heart.text.square`, Usage `chart.bar`, Theme `paintpalette`, Appearance `circle.lefthalf.filled`, Workflows `point.3.connected.trianglepath.dotted`, Bots `cpu` (comme les réglages, PLAN section 5).

### [NAV-5] Lanceur « + » du panneau droit et fil d'Ariane (P3, S)

**Constat.** Le « + » du panneau ouvre « Open a surface » (`PanelSurfaceLauncher.swift:23`) : « surface » est un mot de code. Dans l'en-tête du fil, un « + » sépare le projet du titre (« notes-app + / B4 stop ») et se lit comme un opérateur.

**Proposition.** Titre du lanceur « Open in panel ». Le « + » du fil d'Ariane devient un bouton `square.and.pencil` qui apparaît au survol du nom de projet, avec l'aide « New chat in notes-app ».

### [NAV-6] Menu « … » du fil sur iPhone (P2, S)

**Constat.** Le menu ne contient que Files, Terminal (dont une entrée grisée « No project scripts ») et Git, avec des sous-titres peu clairs (« Turn diffs and worktree changes », « Repository worktrees ») (`MobileNativeRoot.swift:521` à `:545`).

**Proposition.**
```
[ Rename ]  [ Pin ]  [ Share ]          (rangée de 3 actions, style menu iOS)
Find in Chat
Model…                       Opus 5.5
Autonomy                  >  Ask first · Auto · Full access
--------------------------------
Files
Terminal                  >  New terminal · <scripts>
Git                       >  <branch> · Review changes · Commit & push…
--------------------------------
Copy Link
Archive
Delete                       (rouge)
```
« No project scripts » sort du menu (le sous-menu Terminal n'affiche que ce qui existe). Sous-titres réécrits : « Review changes » « See what the agent changed », branche « Switch branch or worktree ».

### [NAV-7] En-tête et navigation de la liste iPhone (P1, M)

**Constat.**
- La liste Chats est une page plein écran posée sur l'accueil, avec une croix en haut à gauche, alors qu'elle est aussi l'onglet « Chats » de la barre d'onglets (capture `ios-F3-swipe.png`). On ne sait pas si on est dans un onglet ou dans une feuille.
- En-tête à droite : Health, Search, cloche, bureau distant (si actif), anneau d'usage « 50 » (`MobileChatsList.swift:750`). L'usage est aussi un onglet.
- Trois styles de titres de section sur un écran (capitales espacées, casse normale grise, casse normale avec chevron et plus).

**Proposition.**
- La liste est la racine de l'onglet Chats, sans croix. L'accueil (nouveau chat avec salutation) s'ouvre par le bouton `square.and.pencil` de l'en-tête, en feuille plein écran avec la transition zoom, comme aujourd'hui dans le fil. La barre d'onglets reste celle décidée (Chats, Pull requests, Usage).
- En-tête : Search et cloche seulement. Health et bureau distant passent dans un menu `ellipsis.circle` (« Health », « Mac screen », « Archived », « Select chats »). L'anneau d'usage devient un badge sur l'onglet Usage quand le seuil d'alerte est dépassé.
- Un seul style de titre de section (`FSectionHeader`, 15 pt semibold secondaire, casse normale).

### [NAV-8] Actions de balayage iPhone (P2, S)

**Constat.** Dans la capture `ios-F3-swipe.png`, Delete est une capsule bleu clair et Archive une capsule indigo : la suppression n'est pas rouge.

**Proposition.** Delete avec `role: .destructive` (rouge système), Archive en `.tint(.purple)` comme Mail, Pin en `.tint(.orange)`, Snooze en `.tint(.indigo)`. Glyphes seuls gardés.

---

## 6. Fil et composer

### [THR-1] État « en cours » et « attend ta réponse » (P1, M)

**Constat.** Mac : en attente, la ligne de la barre latérale dit « Waiting » en gris ; dans le fil, une ligne « Waiting for approval » ambre de 12 pt avec Decline et Approve de 26 pt et un « … » (capture `mac-C1-fail-*.png`, `TimelineInteractiveRows.swift:212`) ; le composer reste « Ask anything ». iPhone : point vert de 6 pt dans l'en-tête pendant le travail, rien d'autre au-dessus du composer.

**Proposition.** Une « ligne d'état » commune, entre le fil et le composer, 32 pt, verre, centrée :

| État | Contenu | Action |
|---|---|---|
| Working | indicateur choisi · « Working · 2m 14s · Running tests » | tap : aller à l'étape ; Stop reste dans le composer |
| Needs you (approbation) | point ambre · « Needs your OK · git push » | tap : aller à la carte |
| Needs you (question) | point ambre · « Question for you » | idem |
| Failed | `exclamationmark.triangle.fill` rouge · « Failed · Provider error » | Retry |
| Read-only (connexion sans contrôle) | `lock` · « View only on this connection » | aucun |

Le placeholder du composer suit l'état : « Answer above, or type to redirect » (approbation), « Type your answer » (question). Aujourd'hui iOS affiche « Send a message to decline and redirect the… » tronqué, y compris pour une question où « decline » n'a pas de sens (capture `ios-ref-question-dark-large.png`).

### [THR-2] Erreurs : le JSON brut passe avant le message (P1, S)

**Constat.** Capture `ios-ref-error-dark-large.png` : la ligne principale dit « Replay (Deterministic) couldn't respond: {"error":{"details":{"hint":"This is the full error body…" avec Retry et Details en texte gris.

**Proposition.** Adopter `FInlineError` (déjà dans `FondationUI.swift`) dans `TimelineFailureRow` :
- titre 15 semibold : « Replay couldn't respond » ;
- cause humaine en une ligne, tirée du code HTTP ou du champ `message` : « The provider returned an error (500). » ;
- boutons : « Retry » en `.borderedProminent` petit, « Details » en `.borderless` qui déplie le corps brut en monospace 12 pt sur fond `secondarySystemFill`, avec « Copy ».

### [THR-3] Le mode de permission ne se voit pas (P1, S)

**Constat.** Mac, mode simple : aucune trace du mode dans le composer (captures Mac). iPhone : « Full access » apparaît sur l'accueil (brouillon) mais plus dans le fil (`ios-ref-approval-dark-large.png`).

**Pourquoi.** Savoir si l'agent peut tout faire sans demander est une information de sécurité, pas un réglage avancé. Le mode simple peut cacher le sélecteur, pas l'état.

**Proposition.** Puce dans la rangée du composer, à gauche du modèle, sur les deux plateformes : `checkmark.shield` « Ask first » (secondaire), `shield.lefthalf.filled` « Auto » (secondaire), `exclamationmark.shield.fill` « Full access » (orange système). En mode simple, la puce est un affichage ; un tap ouvre une explication et, en mode avancé, le sélecteur.

### [THR-4] Carte de question sur iPhone (P2, S)

**Constat.** Capture `ios-ref-question-dark-large.png` : options en lignes sans indicateur de sélection, un bouton rond « + » seul, un bouton rond chevron seul, « Submit answers » en gris au même poids que le texte, « Dismiss without answering » en lien bleu.

**Proposition.**
```
Question                                   1 of 2
Quel transport privilégier sur réseau mobile ?
( ) QUIC 0-RTT                 Recommended
( ) WebSocket binaire zstd
( ) Other…        (ouvre le champ de réponse libre)
[            Submit             ]   prominent, désactivé tant que rien n'est choisi
Skip question                       borderless, secondaire
```
Indicateurs `circle` / `checkmark.circle.fill` (ou `square` / `checkmark.square.fill` pour le choix multiple), « Recommended » en `FPill(tone: .accent)`, haptique `select()` au choix.

### [THR-5] Puces du composer (P2, S)

**Constat.**
- « 📱 2 » dans le composer iOS veut dire « deux simulateurs allumés sur le Mac » (`MobileScreensBrowser.swift:91`), affiché dans tous les fils. Rien ne le dit.
- La puce modèle montre une tuile de deux lettres (« RE », « TB ») et met des majuscules différentes selon la plateforme (« Replay v1 (Local) » sur Mac, « Replay V1 (Local) » sur iPhone).

**Proposition.** Puce appareils : `iphone.gen3` + « 2 » + point vert 5 pt « live », libellé d'accessibilité gardé, et un premier affichage avec l'info-bulle « 2 simulators running on the Mac ». Puce modèle : logo du fournisseur 14 pt (ou `cpu` pour un fournisseur sans logo), nom exact du modèle sans transformation de casse.

### [THR-6] Panneau droit vide sur Mac (P2, S)

**Constat.** Le panneau Changes s'ouvre à 540 pt pour dire « No changes » en petit texte (captures Mac A5, B1, C1).

**Proposition.** Sans changement, le panneau garde sa place mais affiche `FEmptyState("No changes yet", systemImage: "doc.badge.clock", message: "Files the agent edits show up here.")`, ou se replie automatiquement tant qu'il n'y a ni changement ni onglet ouvert par l'utilisateur, et réapparaît (animation `.snappy`) au premier fichier modifié.

### [THR-7] Mode lecture seule (P3, S)

**Constat.** Capture `ios-A4-readonly.png` : le composer garde son allure normale et une note grise dessous dit « This connection cannot control this task. You can still edit your draft. »

**Proposition.** Composer à 0.6 d'opacité avec un cadenas `lock.fill` à gauche du champ, et la ligne d'état [THR-1] « View only on this connection ».

---

## 7. Partage d'écran, aperçus et terminal

### [SCR-1] Bureau distant : barre d'outils (P2, S)

**Constat.** Barre en capsule : Stop (rouge, en premier), Keyboard, Display, Paste to Mac, Mode, et « 30 fps » qui ouvre un menu où se cachent la latence et le codec (`RemoteDesktopView.swift:324`). La barre reste affichée en permanence.

**Proposition.**
- Ordre : Keyboard, Mode, Display, Paste, puis indicateur de qualité, puis Stop en dernier, séparé par 12 pt (moins d'arrêts accidentels au pouce).
- Indicateur toujours visible : point (vert moins de 80 ms, ambre 80 à 200 ms, rouge au-delà) et « 42 ms », chiffres tabulaires ; fps et codec dans le menu.
- La barre se masque après 3 s sans toucher (fondu 0.2 s) et revient au toucher à trois doigts ou au bord bas.
- Reconnexion du flux : dernière image figée floutée (rayon 8) avec la capsule « Reconnecting » de [IOS-1].

### [SCR-2] Simulateurs et appareils (P2, M)

**Constat.** Le panneau Device et le mur « Live devices » (`DeviceLive.swift`, `DeviceWall.swift`) ont un retour de toucher (cercle) et des vignettes à faible cadence, mais aucune indication de fraîcheur ni de qui pilote l'appareil.

**Proposition.** Même puce de fraîcheur que [BOT-11] sur chaque vue ; bandeau fin « Agent is using this device » avec `hand.raised` « Take over » quand le dernier `device_open` vient d'un agent ; sur le mur, contour accent de 2 pt autour de l'appareil piloté.

### [SCR-3] Terminal : icônes et place des contrôles (P2, S)

**Constat.**
- « Close Terminal » utilise `trash` (Mac, `SurfaceViews.swift:2007` ; iOS, `MobileScreensTerminal.swift:448`) : la poubelle annonce une suppression de données.
- iOS : « Open terminal » utilise `arrow.clockwise`.
- Mac : les quatre boutons (scinder, nouvel onglet, fermer) flottent sur la sortie du terminal, en haut à droite (capture `mac-G4-keyboard.png`), au-dessus de la première ligne.

**Proposition.** Fermer : `xmark` ; ouvrir : `plus` ou `terminal` ; scinder : `rectangle.split.2x1` et `rectangle.split.1x2`. Sur Mac, ces boutons passent dans la ligne d'onglets du panneau (à droite de « Terminal 1 »), 24 pt, et la sortie commence sous cette ligne.

---

## 8. Réglages

La structure 6 + 4 sections du PLAN est en place (`SettingsRootView.swift:280`) et c'est la bonne. Les constats portent sur ce qui reste.

### [SET-1] Les réglages globaux des bots sont cachés alors que les bots sont visibles (P2, S)

**Constat.** Raccourci d'arrêt, apps jamais capturées, rétention du journal et permissions du helper sont dans « Automations & bots », section avancée seulement (`SettingsRootView.swift:331`). Or les bots restent visibles en mode simple (arbitrage du mainteneur). La page répète « Bots » trois fois (titre, sous-titre, ligne) (capture `mac-settings-advanced-automations-dark.png`).

**Proposition.** En mode simple, un bloc « Bots » dans Agents avec trois lignes : Computer helper (état et Permissions…), Stop shortcut, Never captured. Le reste reste avancé. Sur la page avancée, titre « Bots » une fois, puis sections « Helper », « Safety », « Privacy ».

### [SET-2] Interrupteurs illisibles avec un thème monochrome (P2, S)

**Constat.** Thème Codex en clair (capture `mac-settings-advanced-general-light.png`) : interrupteurs activés et désactivés presque identiques, gris sur gris.

**Proposition.** Les interrupteurs suivent toujours un vert système (`.tint(.green)`) ou l'accent s'il n'est pas monochrome ; vérifier un contraste de 3:1 entre les deux états (règle WCAG des composants).

### [SET-3] La page General est très longue (P2, M)

**Constat.** General réunit General, Appearance, Chat, Voice et, en avancé, Keybindings : plusieurs écrans de défilement avec des titres de trois tailles.

**Proposition.** Sans changer les 6 sections : sous-entrées dans la barre latérale des réglages quand General est choisi (Appearance, Chat, Voice, Keyboard), qui font défiler jusqu'au bloc, et un seul niveau de titre de bloc (17 pt semibold) puis `FSectionHeader` pour les groupes.

### [SET-4] Descriptions trop longues et jargon (P3, S)

**Constat.** Deux lignes de description sous presque chaque ligne, avec des renvois internes (« Same setting as Boring sidebar in Labs »).

**Proposition.** Une ligne de 70 caractères au plus ; le reste en `.help` (Mac) ou en pied de section ; aucun renvoi vers un autre réglage par son nom interne.

---

## 9. Notifications, Live Activities, widgets, appairage

### [NOT-1] Live Activity d'un bot (P2, S)

**Constat.** Symbole et couleur par statut (bleu, orange, marron, rouge, gris), nom, action, et un seul bouton « Stop all » (`Widgets/FondationBotLiveActivity.swift`). Pas de visage. Stop all arrête tous les bots depuis l'activité d'un seul.

**Proposition.** Avatar du bot (mascotte teintée, 24 pt) en tête ; couleurs de [CORE-2] ; boutons : « Pause » (ce bot) et, pendant une approbation, « Allow » et « Not now » ; « Stop all » reste, en second, `stop.fill` rouge, libellé complet « Stop all bots ». Compact trailing : point d'état plutôt que le nom tronqué à 64 pt.

### [NOT-2] Actions de notification (P2, S)

Voir [IOS-3] pour l'approbation. Autres catégories : « Failed » propose Reply et Mark as read ; ajouter « Retry » (`arrow.clockwise`). Toutes les actions reçoivent une icône SF.

### [NOT-3] Widgets (P3, S)

**Constat.** Deux widgets clairs (Agents, Usage limits). L'audit iOS traite le débordement du Usage medium.

**Proposition.** Même vocabulaire d'état que [CORE-2] dans le widget Agents ; avatar de bot pour les bots ; tap profond vers le fil ou le bot.

### [NOT-4] Appairage et machine hors ligne

Voir [IOS-6] et [IOS-1].

---

## 10. Cohérence transversale

### [CORE-1] Une seule carte d'approbation (P1, M)

**Constat.** Quatre composants et quatre jeux de verbes :

| Où | Composant | Verbes |
|---|---|---|
| Fil, Mac | `TimelineInteractiveRows.swift:212` | Waiting for approval · Decline · Approve · … |
| Fil, iPhone | `MobileThreadCards.swift:131` | APPROVAL NEEDED · Allow once · Allow session · Decline |
| Bot, les deux | `BotApprovalCard.swift` | Needs you · Not now · Go |
| Today | `BotTodayTab.swift`, `MobileBotTodayTab.swift` | Open · Deny · Approve |
| Notifications | `MobileSettingsNotifications.swift:120` | Approve · Deny ; Go · Not now |

**Proposition.** Un composant `ApprovalCard` dans FondationKit, issu de `BotApprovalCard` (le plus abouti), avec :
- en-tête : point ambre, « Needs your OK » (11 semibold), source à droite (« Ops », « notes-app ») ;
- corps : phrase humaine (15 medium), puis la cible : commande en monospace sur fond `secondarySystemFill`, ou capture avec la cible entourée ;
- actions : « Allow » primaire (portée par défaut : session pour les bots, comme Go aujourd'hui ; une fois pour les commandes de fil, comme aujourd'hui), « Not now » secondaire ; un menu `ellipsis` ou un appui long pour « Allow once », « Allow for this session », « Always allow <App> » et « Decline with a note » ;
- une fois répondu : une ligne grise « Allowed for this session · git push » (existe pour les bots).
Variantes : `.inline` (fil), `.row` (Today), et la même hiérarchie dans la notification riche et la Live Activity. Les portées réelles ne changent pas, seuls les mots et la forme s'alignent.

### [CORE-2] Un seul vocabulaire d'état (P1, M)

**Constat.** Fil Mac : Waiting, Done ; bots : Needs you, Working, Sleeping, Paused ; Live Activity bot : Idle, Working, Needs your OK, Paused, Needs attention, Stopped ; Live Activity tour : Setting up, Working, Needs your answer, Finished, Failed ; widgets : working, waiting, done. Couleurs : ambre `#D9A441`, ambre `#F59E0B`, orange, marron, bleu, rouge, rose.

**Proposition.** Un `enum FStatus` dans FondationKit, source unique du mot, du symbole et du ton :

| Statut | Mot | Symbole | Ton |
|---|---|---|---|
| needsYou | Needs you | `hand.raised.fill` | ambre (un seul : `#E0A030` en sombre, `#B7791F` en clair) |
| working | Working | indicateur choisi, ou `circle.dotted` animé | primaire |
| idle | Sleeping (bots) ou rien (fils) | `moon.zzz` | secondaire |
| paused | Paused | `pause.circle` | secondaire |
| failed | Failed | `exclamationmark.triangle.fill` | rouge système |
| done | Done | `checkmark.circle` | vert système, discret |
| stopped | Stopped | `stop.circle` | rouge système |

Lu par la barre latérale, la liste iOS, les en-têtes, la barre de menus, les Live Activities, les widgets et les notifications.

### [CORE-3] Iconographie (P2, S)

Un symbole par concept, partout (Mac, iOS, menus, palette, réglages) :

| Concept | Symbole |
|---|---|
| Nouveau chat | `square.and.pencil` |
| Bot, section Bots | `cpu` (décision du PLAN) ; visage du bot pour un bot précis |
| Ordinateur | `desktopcomputer` / `laptopcomputer` selon le modèle |
| Changes | `plus.forwardslash.minus` |
| Files | `folder` |
| Terminal | `terminal` |
| Preview | `globe` |
| Fermer un onglet ou un terminal | `xmark` |
| Supprimer des données | `trash` (seulement là) |
| Archive | `archivebox` |
| Fork, branche | `arrow.triangle.branch` |
| Pull request | `arrow.triangle.pull` |
| Usage | `chart.bar` |
| Health | `heart.text.square` |
| Mode Ask first / Auto / Full access | `checkmark.shield` / `shield.lefthalf.filled` / `exclamationmark.shield.fill` |
| Proactif | `sparkle` |

### [CORE-4] États vides, chargement, erreur (P2, M)

`FEmptyState`, `FInlineError` et `FPill` existent ; leur adoption est partielle. Exemples encore à part : « Loading scheduled tasks… » dans une boîte avec spinner (réglages avancés), « This bot no longer exists » en texte gris, « No changes » en texte nu. Règle : chargement de liste en squelette de lignes (3 lignes, même hauteur que les vraies, apparition après 150 ms comme le squelette de fil) ; vide en `FEmptyState` ; erreur en `FInlineError` avec Retry.

### [CORE-5] Accessibilité (P2, S)

Points qui ne sont pas dans les audits :
- Les statuts se distinguent aussi par la forme (symbole de [CORE-2]), pas seulement par la couleur, pour le daltonisme.
- La ligne d'état [THR-1] s'annonce à VoiceOver à chaque changement (`AccessibilityNotification.Announcement`), une fois, pas à chaque seconde du minuteur.
- Les puces du composer (mode, appareils, modèle) ont un libellé qui dit l'état et l'action (« Full access. Double-tap to learn more »).
- Le segmenté des bots et les onglets Today et Automation exposent le trait `.isTabBar` / `.isSelected`.

---

## 11. Système de design

### Couleurs (tons)

Un seul jeu de tons, `FTone` dans `FondationUI.swift`, et rien d'autre dans les vues :

| Ton | Usage | Valeur |
|---|---|---|
| accent | action primaire, sélection | accent du thème (`.tint`) |
| needsYou | attente de l'utilisateur, seulement | ambre unique (sombre `#E0A030`, clair `#B7791F`) ; remplace `BotStyle.amber` et `BotProactiveStyle.amber` |
| danger | échec, suppression, arrêt | rouge système |
| success | fini, connecté | vert système |
| neutral | le reste | `.primary`, `.secondary`, `.tertiary` |
| proactive | badge « ✦ Proactive » seulement | rose `#DB2777`, jamais sur un bouton |

Interdits dans les vues : `FStyle.hex(...)` hors des thèmes, `.white` sur l'accent, couleurs de statut choisies localement (Live Activities comprises).

### Espacement

Grille de 4 pt : 4, 8, 12, 16, 20, 24, 32, 48. Marges de contenu : Mac 20, iOS 16 (`FMetrics.hPadding` à aligner : Mac 12 aujourd'hui pour les lignes, 20 pour les pages). Écart entre groupes : 24 (Mac), 20 (iOS), déjà dans `FMetrics.gap`.

### Échelle typographique

Mac (20 tailles en usage aujourd'hui, dont 8.5, 9.5, 10.5, 11.5, 12.5, 13.5) vers 7 tailles :

| Rôle | Mac | iOS (style de texte) |
|---|---|---|
| Légende | 11 | `.caption` (12) |
| Note, métadonnée | 12 | `.footnote` (13) |
| Corps de liste, réglages | 13 | `.subheadline` (15) |
| Corps de fil | 14 | `.body` (17) |
| Titre de carte | 15 semibold | `.headline` (17 semibold) |
| Titre de page | 20 bold | `.title2` (22) |
| Grand titre de marque | 28 serif | `.largeTitle` serif (34) |

Côté code : un `FType` dans FondationKit avec ces rôles, `relativeTo:` sur iOS. Les tailles à demi-point disparaissent.

### Rayons

Concentriques : 6 (puces, petits boutons), 10 (lignes et cartes Mac, `FMetrics.cornerRadius`), 14 (cartes iOS), 20 (cartes flottantes, carte d'approbation), capsule pour les boutons d'action et les états. 11 valeurs en usage aujourd'hui, de 1 à 31.

### Mouvement

Reprendre `MobileMotion` dans FondationKit pour les deux plateformes : `snappy` 0.28 (bascules, insertions), `spring` 0.3 rebond 0.12 (tailles, pastilles), `bounce` 0.35 rebond 0.3 (succès), `fade` 0.18 (Reduce Motion, onglets). Le Mac utilise aujourd'hui surtout `.snappy(duration: 0.2)` en local : aligner.

### Haptiques

`Haptics` (iOS) devient le seul chemin, avec la table de [IOS-7]. Les appels directs à `sensoryFeedback` et aux générateurs UIKit passent par lui.

### Composants à unifier

| Composant cible | Remplace |
|---|---|
| `ApprovalCard` (FondationKit) | carte Mac du fil, carte iOS du fil, `BotApprovalCard`, rangées Today |
| `FStatus` + `StatusMark` | `BotStatusWord`, textes de statut des Live Activities, statut des lignes de fil |
| `StateStrip` (ligne d'état du fil) | point vert de l'en-tête, « Waiting for approval » inline, placeholder variable |
| `ConnectionPresence` + une capsule | `MobileReconnectBanner`, pastille du titre, pastille et carte du fil, notices plein écran |
| `FInlineError` | `TimelineFailureRow` (corps), alertes « Message not sent » pour les échecs réseau |
| `FSectionHeader` | « YOUR BOTS » en capitales, titres de section de la liste iOS, titres à trois tailles des réglages |
| `BotAvatar` (teintes distinctes, emoji) | même composant, rendu enrichi |
| `PairingCodeView` | cartouche de code en haut de l'écran |

Chaque composant vit dans FondationKit, avec une capture de référence clair et sombre, petite et grande taille de texte, dans le banc E2E (et le banc Mac doit produire de vraies images, voir la remarque en tête).
