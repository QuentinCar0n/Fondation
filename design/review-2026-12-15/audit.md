# Revue design Fondation, 15 décembre 2026

Objectif : polir au pixel près sur Mac et sur iOS sans changer le style (look sombre T3 Code,
Liquid Glass sur iOS 26). Comportement inchangé.

## Méthode

- Daemon jetable : `target/debug/fondationd --data-dir /tmp/claude/fondation-design/data up --port 7591`,
  agent Replay, 2 projets et 9 fils (Markdown long avec titres, listes, liste de tâches, citation,
  tableau, deux blocs de code, identifiant très long ; outil en échec ; erreur JSON de fournisseur ;
  plan ; approbation ; fil en cours ; question).
- Mac : build Debug avec un bundle id distinct (`com.ultra.fondation.mac.designreview`), donc aucun
  accès au domaine `com.ultra.fondation.mac`, lancé avec `FONDATION_DAEMON_URL=http://127.0.0.1:7591`
  et les variables de capture (`FONDATION_THREAD`, `FONDATION_PAGE`, `FONDATION_SETTINGS_PAGE`...).
- iOS : build Debug simulateur, lancé avec des arguments de lancement (`-FONDATION_DAEMON_URL`,
  `-FONDATION_THREAD`, `-FONDATION_TAB`), sans écrire dans les réglages de l'app.
- Simulateurs : cette machine n'a pas de simulateur « iPad ». « iPhone » était déjà démarré par une
  autre session (avec l'app installée) ; pour ne pas la perturber, l'audit iOS tourne sur
  « iPhone Duo » (466 × 678 pt, bande capteurs à droite). Aucun simulateur créé.
- Captures : `before/` puis `after/`. Préfixe `mac-` pour le Mac, `duo-` pour iOS.

## Corrigé

| # | Écran | Problème | Correctif | Fichier |
|---|-------|----------|-----------|---------|
| 1 | Timeline Mac (réponses, plan) | Puces, numéros et cases à cocher 12 à 14 pt au-dessus de la première ligne de leur élément ; les éléments d'une liste s'écartaient d'autant (33 pt de pas au lieu de 24). `NSTextView` n'expose pas de ligne de base à SwiftUI, donc `.firstTextBaseline` tombait en haut de la vue. | Guide `.firstTextBaseline` sur le texte sélectionnable Mac, calculé avec `NSLayoutManager.defaultBaselineOffset(for:)` de la police de la première ligne. Écart entre éléments : 6 pt sur Mac (la vue texte n'ajoute pas l'interligne sous sa dernière ligne), 4 pt inchangés sur iOS. Numéros en chiffres à chasse fixe. | `FondationKit/MarkdownView.swift` |
| 2 | Timeline Mac et iOS | Une puce `-` sous un élément numéroté s'affichait « 1. • texte » : numéro inventé plus puce dans le texte. | `NumberedItem.bullet` : l'élément garde sa puce (◦, « Nested bullet point » pour VoiceOver), sans numéro ni « • » ajouté au texte, et ne décale plus la numérotation imbriquée. | `FondationKit/MarkdownView.swift` |
| 3 | Carte d'approbation Mac | Bouton « More approval options » (…) rendu à environ 18 × 14 pt : `.borderlessButton` ignorait le cadre 26 × 26 de son libellé, plus petit et plus bas que Decline / Approve. | `.menuStyle(.button)` + `.buttonStyle(.plain)` sur Mac, zone de clic rectangulaire, icône à la couleur du texte. 26 × 26, aligné sur ses voisins. | `FondationKit/TimelineInteractiveRows.swift` |
| 4 | Pages Pull requests et Issues (Mac) | Barre de 44 pt : titre de la page 4 pt plus haut que les boutons de fenêtre, le wordmark de la barre latérale et l'en-tête d'un fil (52 pt). Saut visible en passant d'un fil aux PRs. | `ALC.bar` = 52. Vaut aussi pour l'en-tête du détail (`ActivityDetailHeader`). | `FondationMac/ActivityListChrome.swift` (+ 3 commentaires) |
| 5 | Liste des fils iOS | Un fil en échec affichait le JSON brut du fournisseur en rouge (`{"error":{"details":...`). | Même règle que la bannière du fil : `ThreadErrorMessage.collapsed` garde le message (« Replay agent: the provider is overloaded... »). | `FondationMobile/MobileChatsList.swift` |

## Relevé par écran (non corrigé)

Laissé tel quel : hors périmètre (zones d'autres agents), changement de comportement, ou parité T3
voulue. À reprendre dans une passe dédiée.

### Timeline et composer

- Mac, iOS : la réponse de l'assistant suit Dynamic Type (iOS), mais pas la bulle utilisateur,
  « Worked for », la carte d'erreur ni le composer (tailles fixes 12 à 15 pt). À taille
  « Accessibility L », le corps est deux fois plus grand que tout le reste (`duo-09`).
- Mac : la rangée d'actions sous une réponse (copier, lire, bifurquer, répondre) commence 5 pt à
  droite du bord du texte (marge interne des boutons) : décalage optique.
- Mac : les blocs de code coupent les lignes longues au bord sans dégradé ni indicateur de défilement.
- Mac : carte d'approbation expirée : « Waiting for approval » reste affiché alors que la réponse dit
  « Délai d'approbation expiré » (comportement, pas du style).
- Mac : le composer d'un fil n'affiche ni modèle ni contrôles hors focus, alors que celui d'un
  nouveau fil les montre sous la boîte : écart à vérifier contre T3.
- iOS : la pastille « 2 devices open » flotte au-dessus du composer et masque le contenu au défilement
  (fonction devices, autre agent).
- Carte d'erreur de tour (Mac « couldn't respond », iOS « Provider error ») : boutons Retry / Copy
  details / Switch model de 22 pt de haut sur Mac. Zone de l'agent « turn error card » : non touchée.

### Barre latérale et liste des fils

- Mac : la marque du fournisseur Replay est un glyphe de quelques pixels en fin de ligne « machine ».
  Fournisseur de test seulement, les vrais fournisseurs ont un logo.
- Mac : barre de compte en bas de la barre latérale (squelette gris) : agent « account bar ».
- iOS : bannière « Mac is overloaded » posée sur la rangée de filtres (agent « connection
  reliability »).
- iOS : la deuxième ligne d'une carte ne porte que le logo du fournisseur (parité T3 v2, gardé).

### En-tête de fil

- Mac : en-tête cohérent (52 pt, fil d'Ariane projet / titre). Rien à signaler après le correctif 4.
- iOS : titre et sous-titre centrés dans la barre Liquid Glass, groupe terminal / Git / fichiers à
  droite. Pas de défaut vu sur iPhone Duo.

### Settings

- Mac : interrupteurs à l'état Off peu contrastés sur fond sombre (style système `.switch`).
- Mac : seul le groupe « Workspace » de la navigation a un intitulé ; les autres groupes n'en ont pas.
- iOS : « Customize Fondation » en gras, seule ligne en gras de la liste (choix de mise en avant, gardé).

### Usage

- Mac et iOS : états d'erreur par fournisseur lisibles, rayons et marges réguliers. Écart de 12 pt
  sous le contrôle segmenté iOS contre 22 pt entre sections. Zone « usage banner » d'un autre
  agent : non touchée.

### Pull requests

- Mac : état vide propre (illustration, titre, texte, « Check again »). Le champ de recherche prend
  le focus à l'ouverture (anneau bleu) : voulu.
- iOS : squelettes de chargement sans fin quand aucun compte GitHub n'est relié (pas d'état vide ni
  d'erreur après le délai).

## Vérifications

- Build Mac Debug : réussi (`CODE_SIGNING_ALLOWED=NO` : la config Debug signe désormais, et le
  profil générique ne couvre pas le bundle id de revue).
- Build iOS Debug simulateur : réussi (au deuxième essai : des fichiers d'autres agents étaient en
  cours d'édition).
- `swift test` dans `apple/Packages/FondationKit` : 180 + 38 + 14 tests réussis, dont 2 nouveaux
  (`MarkdownNestedListTests`).
- Captures après correctif : `after/` (mêmes noms que `before/`).
