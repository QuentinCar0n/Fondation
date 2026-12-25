# Fondation : revue UI/UX complète (2026-12-22)

Revue des apps Mac et iPhone, et du code partagé, branche `feat/bots`. La revue elle-même n'a modifié aucun code. La vague 1 a été faite ensuite, le même jour : voir « Suivi ». Les constats ci-dessous décrivent l'app avant la vague 1.

## Suivi

**Vague 1 : codée le 2026-12-22, commit `8838cb90`.** Constats traités : 1 (avancé de la vague 2), 5, 8, 9, 10, 11, 13, 15, 16, 17, 18, 20, 24, 27, et la première partie du 2.

| N° | Ce qui a changé |
|---|---|
| 1 | Une seule carte de question sur iPhone et Mac. Une question à la fois, avec « Question 1 of 2 », Back, Next, puis Submit. « Skip all » passe tout le formulaire. |
| 2 | Les lignes de la liste iPhone suivent la taille de texte du système. Le plafond de 1,4 ailleurs est retiré par la vague 3. |
| 5 | Panneau de droite du Mac fermé au premier lancement, ouvert sur Changes au premier fichier modifié. Le choix de la personne est mémorisé, et le panneau ne se rouvre pas seul dans un chat où elle l'a fermé. |
| 8, 9 | Accent du thème partout, y compris « Approve and run ». |
| 10, 11, 13 | Gris lisibles sur Mac (`#8A8A8A`, `#6B6B6B`), fond Mac `#141415`, fond iPhone `#0A0A0A` partout (décision D5). |
| 15 | « Not now » gris dans Notifications, dans le chat et dans les notifications du système. |
| 16 | Fermer à gauche sur toutes les feuilles iPhone relevées, Notifications comprise. |
| 17 | La ligne « Search » est retirée. Le champ de recherche reste toujours visible en haut de la liste. |
| 18 | Déconnecté, Réglages montre une seule fois « Sign in ». |
| 20 | Lecture seule : une phrase au-dessus du champ, et le champ est estompé et inactif. |
| 24 | iPhone : la page s'appelle « AI accounts », et sa sous-page « Accounts ». Les pages du Mac gardent « Providers » et « Accounts ». |
| 27 | Mac : « Done » seulement pour un chat fini que la personne n'a pas ouvert depuis. Le nom du projet disparaît des lignes quand il n'y a qu'un projet. |

**Correction sur le constat 27.** « Done » ne durait déjà que deux minutes après la fin d'un chat. Le banc, qui crée beaucoup de chats en peu de temps, donnait l'impression qu'il restait partout. Le vrai défaut était plus petit : il s'affichait aussi sur un chat déjà lu.

**Contrôles.**

- Tests de `FondationKit` : tous verts. Les apps Mac et iOS compilent.
- Banc Mac : QU2, BT2, EC1, A6 et D1 passent. Nouveau scénario PN1 : le panneau reste fermé sans modification, s'ouvre au premier fichier modifié, et ne revient pas dans un chat où la personne l'a fermé.
- Banc iPhone : QU1, BT1, LK1, C2A, NAV1, G7 et NT1 passent. A4 (lecture seule) passe au second essai : au premier, l'app n'était pas encore connectée au Mac.
- Trouvé et corrigé pendant ces passages, en très grand texte : le chevron et le Stop de la carte de question sortaient de leur rond, et la puce des options n'était pas alignée sur leur première ligne.
- Lint de la charte sur les fichiers modifiés : 589 signalements avant, 578 après.
- EC1 échouait parfois au premier essai : l'épingle de la carte de détails revenait d'un passage interrompu. Corrigé dans le scénario.
- Non vus : l'iPad et un appareil réel. L'ouverture du panneau est testée avec l'agent de test, pas avec un vrai agent.

| Mots à l'écran, en anglais | Avant | Après | Plafond 35.10 |
|---|---|---|---|
| Question simple, iPhone | 10 | 5 | 15 |
| Chat en lecture seule, iPhone | 18 | 6 | 20 |
| Réglages déconnecté, iPhone (premier écran) | 23 | 21 | 60 |
| Liste, iPhone | 16 | 15 | 25 |

**À savoir.** En lecture seule, on ne peut plus préparer un brouillon dans le champ. Le scénario `K1.yaml`, qui appartient à une autre session, doit ouvrir le panneau de droite avant de presser `fd.panel.newTab`.

**Décisions prises par Quentin le 2026-12-22 :** les quatre conseils sont acceptés (voir à la fin). Le panneau de droite est fait. Le premier écran Mac et le mot « Permissions » sont dans la vague 2. Le simulateur `iPad` reste à créer.

**Vague 2 : codée le 2026-12-22, commit `c783c835`. La bande de limite (choix A) est dans `969f984e`.** Constats traités : 3, 4, 6, 7, 14, 19, 21, 22, 23, 25, 26, 28. Le 12 a été corrigé par une autre session.

| N° | Ce qui a changé |
|---|---|
| 3 | Un seul message de limite sur Mac et iPhone. Depuis le 23 décembre (choix A de Quentin), c'est une bande en haut du champ de message : « Usage limit », « Resumes at 9:03 PM », le bouton « Use Backup », et le reste dans « … ». La ligne d'erreur du chat ne répète plus le message. Les notifications disent « Usage limit until 9:03 PM », en ambre et non en rouge. |
| 4 | Premier écran Mac : une seule liste de quatre étapes, puis deux étapes facultatives, Fondation Connect et iPhone. Un seul bouton plein à la fois. |
| 6 | Écrire pendant une demande d'accord la refuse et envoie le message. Stop fonctionne pendant l'attente, sur Mac et iPhone. |
| 7 | « Expired » dans les listes jusqu'à l'ouverture du chat, et « Ask again » dans le chat. La bannière et la notification push disent « Request expired » au lieu de « Finished ». |
| 14 | Une seule règle de fond pour les listes iPhone : page dans la couleur du fond, cartes par-dessus. Exception : les pages des bots gardent leur fond, décision écrite dans `docs/design/2026-12-19-bots-review.md`. |
| 19 | iPhone : un seul écran Changes dans un chat. Il reprend toutes les options du panneau. Sans modification, il dit « No changes ». |
| 21 | Code d'appairage iPhone : une seule feuille, la même partout. |
| 22 | Mac : pendant qu'un chat attend une réponse, seules les bannières urgentes s'affichent. |
| 23 | Mac : un seul Échap ferme les Réglages, et le curseur arrive dans leur recherche à l'ouverture. |
| 25 | « Permissions » partout, « Autonomy » disparaît. |
| 26 | Un seul mot, « chat », dans 494 textes d'interface qui disaient « thread » ou « task ». |
| 28 | Usage à zéro : une phrase au lieu d'une courbe plate, et plus de lignes à zéro. |

Trouvé en regardant les captures, et corrigé :

- Réglages Mac : les interrupteurs, la carte choisie et le champ actif gardaient un bleu à part. Ils suivent l'accent de l'app.
- Usage iPhone en clair : l'heure de reprise était écrite en noir sur gris foncé.
- Le code QR d'appairage n'avait pas de nom pour VoiceOver.
- iPhone : après Changes, le panneau ne pouvait plus montrer Files.
- Notifications iPhone : les icônes de « Recent » sont alignées sur le titre, comme celles de « Needs you ».

**Contrôles.**

- Tests de `FondationKit` : tous verts (1199). Tests Rust des paquets modifiés : verts. Les apps Mac et iOS compilent.
- Banc Mac : A6, A7, A8, C7, ST1, PN1, QU2 et EC1 passent.
- Banc Mac et iPhone ensemble : I2, C1, C2, C4, C8 et D1 passent.
- Banc iPhone : A2 (appairage réel), QU1, NAV1, NT1, PH1, US2 et BK1 passent. NT1 et PH1 ont demandé des corrections, puis ont repassé.
- Les scénarios n'ont pas tous été relancés après les dernières retouches (accent des Réglages, bannière « Request expired », texte de Changes). Ceux qui touchent ces écrans l'ont été.
- Nouveaux scénarios : C7 (écrire et Stop pendant une demande, Mac), C8 (demande expirée), ST1 (Échap dans les Réglages).
- NT1 tolère maintenant deux alertes de l'audit d'accessibilité. La dernière ligne visible, coupée par le bas de l'écran, échoue au contraste alors que sa couleur donne 5,4:1 en clair et 6,7:1 en sombre. Et l'alerte « texte coupé » sans élément, déjà connue, a changé de nom dans l'outil.
- Non vus : l'iPad et un appareil réel. Les demandes d'accord et les limites sont testées avec l'agent de test, pas avec un vrai agent.

| Mots à l'écran, en anglais | Avant | Après | Plafond 35.10 |
|---|---|---|---|
| Premier écran Mac | 143 | 33 | 30 |
| Limite d'usage, iPhone | 20 | 8 | 20 |
| Changes sans modification, iPhone | 17 | 3 | 20 |
| Code d'appairage, iPhone | non compté | 13 | 15 |

Le premier écran Mac compte 28 mots sans « Privacy policy », texte protégé, et sans les noms des agents trouvés, qui sont une donnée.

**À savoir.**

- `apple/Localization/`, qui appartient à une autre session et n'est pas encore installé, utilise les textes anglais comme clés. Environ 600 clés sont à renommer avec la même règle, sinon ces textes resteront en anglais.
- Les messages d'erreur du daemon disent encore « thread ».
- iPhone, brouillon pas encore envoyé : Changes s'ouvre toujours dans le panneau, car l'écran unique a besoin d'un chat.

**Décision attendue.** La pastille sur l'icône compte toutes les notifications non lues, la cloche seulement ce qui attend une réponse. Conseil : que l'icône compte aussi seulement ce qui attend une réponse.

**Vague 3 : tailles de texte, codée le 2026-12-23.** Constat traité : le reste du 2, et la partie « tailles » de la cause commune.

| Sujet | Ce qui a changé |
|---|---|
| Une seule règle | `TextFont` (`FondationKit`) remplace les tailles en dur. Le texte suit la taille du système sur iPhone, et Réglages > Apparence > Text size sur Mac (12 à 20). |
| Plafond | Le plafond de 1,4 sur le texte iPhone est retiré (décision D6 c). Restent limités : la rangée du champ de message, les titres de barre, les pastilles. |
| Symboles | Ils grandissent avec le texte et s'arrêtent à 1,4, avant de sortir de leur cadre. |
| Très grand texte, iPhone | Les lignes passent sur plusieurs lignes au lieu de finir par « … ». La valeur ou l'interrupteur va sous le libellé. Les choix côte à côte (thème, clair ou sombre) passent l'un sous l'autre. L'accueil montre seulement les chats récents qui tiennent. |
| Garde | `scripts/check-text-sizes.sh` refuse une nouvelle taille en dur, au commit et dans la CI. Dix fichiers en sont exemptés, avec la raison : widgets, extension de notification, dessins Mermaid, et deux fichiers d'un autre chantier. |

| Tailles de texte écrites en dur | Mac | Partagé | iPhone |
|---|---|---|---|
| Avant la vague 3 (`969f984e`) | 1285 | 901 | 202 |
| Après | 0 | 9 | 49 |

Les tailles restantes sont dans les fichiers exemptés. Le compte diffère de celui de « Cause commune » : il ne prend que `.system(size:` suivi d'un nombre.

**Contrôles.**

- Tests de `FondationKit` : verts, avec `TextFontTests`. Sa partie iPhone (UIKit) compile mais n'a pas été lancée. Les apps Mac et iOS compilent.
- Nouveau scénario TS1 : Mac à 16, 20 et 12, iPhone en taille normale et en très grand texte. TS1, NAV1, I2 et QU1 passent sur le simulateur `iPhone`. NAV1 a échoué une fois, pendant qu'une autre session utilisait le même simulateur, puis a passé seul. Deux tests sensibles à la charge du Mac (dictée, réception des messages) ont échoué une fois, puis ont passé.
- À la taille normale, les écrans regardés sont les mêmes qu'avant.
- Lint de la charte sur les fichiers modifiés : même nombre de signalements avant et après.
- Non vus : l'iPad et un appareil réel. En très grand texte, seuls les écrans de TS1, NAV1, I2 et QU1 ont été regardés. D'autres lignes peuvent encore finir par « … ».

**À savoir.**

- Mac : les menus et boutons natifs gardent la taille de macOS, même à 20. macOS ignore la taille de police qu'on leur donne (mesuré).
- Le champ « Search chats » et ses marges, en très grand texte, sont dessinés par le système.
- iPhone, Apparence : dans la vignette « System », les deux moitiés se chevauchent. C'était déjà le cas avant.

## Verdict

L'app est soignée écran par écran. Ce qui la tire vers le bas, c'est le même objet dessiné deux fois : deux cartes de question, deux messages de limite, deux guides de démarrage, deux écrans « Changes », deux noms pour les comptes IA, deux côtés pour le bouton Fermer.

La suite la plus rentable n'est donc pas d'ajouter du design, mais de garder une seule version de chaque chose. Aucune proposition ci-dessous ne retire une fonction.

## Ce qui a été regardé

| Source | Contenu |
|---|---|
| Captures | 318 images du banc de ce matin (`design/e2e/2026-12-22-final-fb7/shots/`), iPhone et Mac, clair, sombre, très grand texte |
| Explorations | Deux parcours libres de testeurs simulés (`explore-P3.md` iPhone, `explore-P4.md` Mac) |
| Accessibilité | Les fichiers `audit-*.json` du même passage |
| Code | Relecture ciblée pour confirmer chaque constat marqué « code » |

Limites à connaître :

- **iPad : non couvert.** Il n'y a plus de simulateur iPad sur ce Mac et aucune capture iPad récente. Voir la décision 3.
- Les captures datent du build `22dd00be`, juste avant le commit des Réglages (`39913977`). Les nouveaux Réglages ont été vus en rendus, pas dans ces captures.
- Les textes « Replay », « QU1 », « LK1 » viennent de l'agent de test, pas de l'app.
- Non couverts : Apple Watch, appareils réels, animations en mouvement, VoiceOver à l'oreille, bots avec de vraies données.

Notation. Priorité : **P1** gêne une action ou se voit tout de suite, **P2** incohérence visible, **P3** détail. Effort : **S** un ou deux fichiers, **M** un composant partagé et ses usages, **L** toute l'app.

## P1

### 1. Deux cartes de question différentes sur iPhone (M)

- **Constat.** Plusieurs questions : cases à cocher, compteur, boutons Skip et Submit. Une seule question : lignes sans case, « + » isolé, « Submit answers » (au pluriel) en texte gris, lien bleu « Dismiss without answering ». La seconde ne montre pas que les lignes se choisissent.
- **Preuve.** `ios-QU1-form-open.png`, `ios-QU1-single-open.png`. Code : `MobileThreadCards.swift:215` et suivantes pour la carte simple, `QuestionFormCard.swift:22` pour l'autre. Le Mac utilise déjà `QuestionFormCard` (`ComposerTimelineExtras.swift:2117`).
- **Proposition.** Utiliser `QuestionFormCard` pour une question aussi. Bouton « Submit » au singulier. Garder le « + » dans le champ de réponse libre.

### 2. Le grand texte ne marche pas sur iPhone (M, puis L)

- **Constat.** Dans la liste, les titres de chats et de projets ne grandissent pas du tout, alors que « Health » et « Pinned » grandissent. Partout ailleurs, la croissance s'arrête à 1,4 fois. Cela contredit la décision D6 (pas de plafond sur le contenu).
- **Preuve.** `ios-NAV1-list-dark.png` face à `ios-NAV1-list-AX5-dark.png`. Code : `MobileChatsOrganized.swift:163`, `:223`, `:352` (tailles fixes), `MobileType.swift:13` (plafond de 1,4). Côté code partagé, `FondationKit` compte environ 1000 tailles fixes.
- **Proposition.** D'abord les lignes de la liste (`.scaled`). Ensuite retirer le plafond pour le contenu, avec passage en colonne quand `isAccessibilitySize` est vrai.

### 3. Limite d'usage annoncée deux fois, avec deux messages qui se contredisent (M)

- **Constat.** Une carte dit « Resets 8:22 AM » avec « Retry ». Juste dessous, un bandeau dit « Resumes at 8:22 AM » avec « Cancel auto-resume ». On ne sait pas s'il faut agir. Sur Mac, « Switch account » et « Continue with Backup » nomment la même idée de deux façons.
- **Preuve.** `ios-I2-ios-offer.png`, `mac-I2-mac-offer.png`. Code : `HumanError.swift:120`, `ShellViews.swift:358`, `MobileBanners.swift:82`.
- **Proposition.** Un seul bloc : « Usage limit reached. Resumes at 8:22 AM ». Bouton principal « Continue with Backup ». Le reste (Retry now, Cancel auto-resume, Snooze, Details) dans un menu.

### 4. Le premier écran Mac montre deux guides en même temps (M)

- **Constat.** Une liste « Setup 2 of 5 » puis une seconde suite numérotée 1, 2, 3, avec les mêmes sujets : agents et projet apparaissent deux fois. Environ 143 mots, là où la charte en accepte 30. Deux boutons pleins, « Choose folder… » et « Start », se disputent l'attention.
- **Preuve.** `mac-A6-checklist.png`. Code : `WelcomeSetupChecklist.swift`, `WelcomeView.swift:195`.
- **Proposition.** Garder la liste seule. La connexion devient une étape facultative, « Find my projects » va à côté de « Choose folder… ». L'explication n'apparaît que sur l'étape en cours. Environ 27 mots.

### 5. Le panneau de droite du Mac s'ouvre vide (S)

- **Constat.** Un tiers de la fenêtre affiche « No changes » sur presque toutes les captures. Le chat est serré pour rien. Déjà signalé le 18 décembre (THR-6).
- **Preuve.** `mac-C1-done.png`, `mac-QU2-plan-open.png`. Code : `FondationMacApp.swift:221`, `showRightPanel = true`. L'état n'est pas enregistré : le panneau revient à chaque lancement, même après l'avoir fermé.
- **Proposition.** Fermé au départ, ouvert seul au premier fichier modifié, et le choix de la personne est mémorisé.

### 6. Écrire pendant une demande d'accord échoue avec un message technique (M)

- **Constat.** Le champ dit « Answer above, or type to redirect ». L'envoi renvoie « thread is busy (state=awaiting_input); use steer or queue instead ». L'app promet une action qui échoue.
- **Preuve.** `explore-P4.md`, Mac. Code : `ThreadStatusLine.swift:137`, `MobileShell.swift:2310`, `crates/fondation-orchestrator/src/error.rs:11`.
- **Proposition.** Tenir la promesse : refuser la demande en attente, puis envoyer le message. À défaut, changer le texte du champ. Dans tous les cas, ne jamais montrer cette phrase brute.
- **À reproduire.** Le même parcours a noté que Stop, pressé deux fois, ne faisait rien pendant une demande d'accord.

### 7. Une demande expirée ne laisse aucune trace utile (M)

- **Constat.** Une fois la demande expirée, rien ne le dit dans la liste ni dans la recherche, et aucun bouton ne la relance.
- **Preuve.** `explore-P3.md`, iPhone.
- **Proposition.** Un état « Expired » dans la liste et un bouton « Ask again » dans le chat.
- **À reproduire.** Le même parcours a vu un badge 12 sur l'icône alors que Notifications disait « All clear ». Le correctif du badge (`b3ae2025`) était pourtant dans ce build.

## P2

### Couleur et contraste

| N° | Constat | Preuve | Proposition | Effort |
|---|---|---|---|---|
| 8 | « Approve and run » est orange. L'accent choisi (D1) est l'indigo. Texte blanc sur cet orange : 3,1:1. | `SharedViews.swift:1274`, `mac-QU2-plan-open.png` | Accent du thème | S |
| 9 | L'ancien bleu reste dans une dizaine d'endroits : premier écran, champs du composer, cartes de demande iPhone. | `WelcomeView.swift:989`, `ComposerControls.swift:671`, `MobileThreadCards.swift:19` | Accent du thème partout | S |
| 10 | Gris le plus clair du texte Mac : 3,9:1 en sombre, 2,8:1 en clair. Une quarantaine de textes l'utilisent. L'iPhone est déjà corrigé. | `FStyle.swift:42` | Reprendre les gris iPhone, `#8A8A8A` et `#6B6B6B` | S |
| 11 | Fond du Mac noir pur, à côté d'une barre latérale gris moyen. La décision D5 demande `#141415`. | `FStyle.swift:21` | Appliquer D5 | S |
| 12 | Page Usage sans données, iPhone en sombre : le fond ne couvre que la largeur du texte. Deux bandes noires apparaissent sur les côtés. | `ios-NAV1-usage-dark.png` (`#0A0A0A` au centre, `#000000` aux bords), `MobileScreensUsageLimits.swift:217` | Déjà corrigé par une autre session, pas encore commité | S |
| 13 | L'accueil iPhone est noir pur, la liste est en `#0A0A0A` : le fond change en passant de l'un à l'autre. | `ios-NAV1-home-dark.png`, `ios-NAV1-list-dark.png` | `#0A0A0A` partout, selon D5 | S |
| 14 | Fonds inversés entre feuilles iPhone : Notifications a une page grise et des cartes blanches, Réglages l'inverse. | `ios-NT1-items-light.png`, `ios-NAV1-settings-light.png` | Une seule règle | M |
| 15 | « Not now » est rouge dans Notifications et gris dans un chat. Refuser n'est pas détruire. | `NoticeInboxSheet.swift:308` | Gris partout | S |

### Navigation et répétitions

| N° | Constat | Preuve | Proposition | Effort |
|---|---|---|---|---|
| 16 | Bouton Fermer : à gauche sur au moins 19 feuilles iPhone, à droite sur au moins 13, plus Notifications. | `MobileThreadGit.swift:668`, `MobileSubagents.swift:188` | À gauche partout, comme dans les nouveaux Réglages | S |
| 17 | La liste iPhone a un champ de recherche et une ligne « Search ». | `ios-NAV1-list-dark.png` | Garder le champ, qui ouvre la même recherche | S |
| 18 | Réglages déconnecté : « Sign in » en titre, puis « Sign in » en première ligne. | `ios-NAV1-settings-light.png` | Garder la ligne | S |
| 19 | Deux écrans « Changes » au dessin différent sur iPhone. | `ios-D1-diff.png`, `ios-PH1-changes-dark.png` | Un seul en-tête et une seule vue de diff | M |
| 20 | Chat en lecture seule : dit deux fois, avec un champ qui paraît actif. Déjà signalé le 18 (THR-7). | `ios-A4-readonly.png`, `MobileThreadB1Composer.swift:153` | Une phrase, champ estompé | S |
| 21 | Le code d'appairage passe dans une bulle posée sur l'en-tête, et recouvre les boutons. | `ios-A2-approval-code.png`, `MobilePairing.swift:69` | Une petite feuille avec le code en grand | S |
| 22 | Sur Mac, le bandeau « Finished » d'un autre chat se pose juste au-dessus de la question à laquelle on doit répondre. | `mac-QU2-single-open.png` | Le montrer dans la barre latérale quand une question attend | S |
| 23 | Réglages Mac : trois Échap pour fermer, le curseur reste dans la recherche derrière la fenêtre. | `explore-P4.md` | Un seul Échap, curseur dans les Réglages | S |

### Mots

| N° | Constat | Preuve | Proposition | Effort |
|---|---|---|---|---|
| 24 | La ligne « AI accounts » mène à des pages « Providers ». | `MobileSettingsHome.swift:42`, `MobileSettingsProviders.swift:111` | « AI accounts » partout | S |
| 25 | « Autonomy » dans les bots et le menu du chat, « Permissions » dans le composer et les Réglages. | `MobileNewBotSheet.swift:180`, `MobilePermissionChip.swift:31` | Un seul mot, voir décision 4 | S |
| 26 | « thread », « chat » et « task » pour le même objet. « Thread settings » est le titre de la feuille de modèle. | `MobileComposerViews.swift:1277` | « chat » partout, « Model » pour cette feuille | M |

### Densité

| N° | Constat | Preuve | Proposition | Effort |
|---|---|---|---|---|
| 27 | « Done » vert sur presque toutes les lignes du Mac, et le nom du projet répété à chaque ligne. « Needs you » se perd. | `mac-C1-done.png` | Rien pour un chat fini et lu, comme sur iPhone | S |
| 28 | Usage, onglet Cost à zéro : la courbe plate est dessinée à mi-hauteur, comme une vraie dépense, et les totaux alignent des zéros. | `ios-US2-periods.png` | Zéro en bas du graphique, ou une phrase | S |

## P3

- La palette du Mac liste « New chat in notes-app » deux fois, dans Suggested puis Create (`PaletteGroups.swift:98`).
- Le point rouge à côté d'un projet n'a pas d'explication à l'écran, seulement pour VoiceOver (`MobileChatsOrganized.swift:353`).
- Titres en capitales : What's New (`MobileWhatsNewSheet.swift:67`). Ceux de la carte de question sont partis avec la vague 1.
- « 6 min. ago » dans Notifications, « 6m » dans la liste.
- La mini-carte du chat s'affiche sur Mac même pour deux messages.
- La barre d'outils du terminal recouvre la ligne de saisie sur Mac (`mac-EC1-open.png`).
- L'image de What's New est vide sur la capture Mac (`mac-M1-mac-sheet.png`). Peut-être une capture trop tôt : à vérifier.

## Cause commune

Les tailles, les couleurs et les composants ne passent pas toujours par le système de design.

| Mesure dans le code | Mac | Partagé | iPhone |
|---|---|---|---|
| Tailles de texte écrites en dur | 1373 | 1000 | 162 |
| Tailles qui suivent le réglage système | 3 | 73 | 1664 |

Corriger écran par écran ferait revenir le problème. La vague 3 a traité cette cause pour les tailles : voir « Suivi ».

## Ce qui est bon, à ne pas toucher

- L'accueil iPhone : une phrase, cinq chats, un champ. Rien de trop.
- Le composer, réduit à « + », modèle, micro et envoi, identique partout.
- Les Réglages iPhone, courts et bien groupés, et le nouveau bouton (i).
- Notifications : « Needs you » passe avant « Recent ».
- Usage avec des données : pourcentage restant, barres et heure de reprise se lisent vite.
- Les couleurs de texte iPhone, au-dessus de 4,5:1 dans les deux modes.

## Ordre conseillé

1. **Vague 1, corrections courtes et visibles (faite, voir Suivi).** 1, 5, 8, 9, 10, 11, 13, 15, 16, 17, 18, 20, 24, 27, et la première partie du 2.
2. **Vague 2, une seule version de chaque chose (faite, voir Suivi).** 3, 4, 6, 7, 14, 19, 21, 22, 23, 25, 26, 28.
3. **Vague 3, la cause (faite, voir Suivi).** Retirer le plafond de texte, passer `FondationKit` puis le Mac sur les tailles du système, avec un contrôle automatique qui refuse une nouvelle taille en dur.

## Lignes de la charte

**Mots à l'écran** (avant, après visé, plafond 35.10). Comptés à la main sur les captures, en anglais, « après » est une cible.

| Écran | Avant | Après visé | Plafond |
|---|---|---|---|
| Premier écran Mac | 143 | 27 | 30 |
| Limite d'usage iPhone | 20 | 14 | 20 |
| Liste iPhone | 16 | 15 | 25 |

**Retiré :** rien. C'est une revue, aucun code n'a changé.

**Règles non suivies :** 35.10, plafond de mots dépassé par le premier écran Mac. Les mots sont comptés en anglais et non en français, car ces captures sont en anglais.

**Décisions demandées à Quentin (toutes acceptées le 2026-12-22) :**

1. **Panneau de droite du Mac** : fermé au départ et ouvert au premier fichier modifié ? Conseil : oui.
2. **Premier écran Mac** : garder la liste « Setup » seule, en y rangeant les trois étapes du bas ? Conseil : oui.
3. **iPad** : autoriser la recréation d'un simulateur `iPad` ? La règle interdit d'en créer, et sans lui l'iPad ne peut pas être revu. Conseil : oui, un seul.
4. **Mot unique** pour ce que l'agent a le droit de faire : « Permissions » ou « Autonomy » ? Conseil : « Permissions ».
