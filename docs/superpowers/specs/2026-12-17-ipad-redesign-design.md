# Refonte iPad : coquille native (design)

Date : 2026-12-17
Statut : validé en conversation, en attente de relecture de la spec

## 1. Contexte et objectif

La version iPad de Fondation est désagréable à utiliser. Trois douleurs sont prioritaires :

- **Navigation confuse** : la barre latérale disparaît ou réapparaît mal, le bouton de barre latérale flotte et peut recouvrir un titre, la ligne ouverte n'est pas surlignée, le retour arrière est incohérent.
- **Rotation et multitâche** : le layout casse ou se reconstruit en rotation, en Split View, en Slide Over et en Stage Manager.
- **Fil et inspecteur** : les panneaux (Files, Diff, Terminal), l'inspecteur, les popovers et le sélecteur de modèle sont mal placés ou se superposent.

Cause racine constatée dans le code : le layout iPad est fait main.

- `MobileScreensIPadChatsSplit` (`MobileScreensIPad.swift`) construit le split avec `HStack` + `GeometryReader` + `@AppStorage("fondation.ipad.sidebarVisible")`. Il est copié trois fois (Chats dans `MobileNativeRoot.swift`, PRs/Issues et Réglages dans `MobileNativeTabs.swift`).
- `MobileShellView` (`MobileShell.swift`) contient un deuxième split interne : barre latérale de 256 pt, inspecteur ancré avec `MobileScreensPaneDivider`, panneau droit en overlay, sélecteur de modèle et Details en `ZStack` avec des voiles `Color.black.opacity(0.0001)` plein écran.
- Le mode split dépend de la size class (`MobileScreensIPad.split(sizeClass)`). Un changement de size class reconstruit le détail et la page bot (audit UI du 2026-12-17, P2).
- Plusieurs vues lisent `UIScreen.main`, faux en Split View et Stage Manager.

Objectif : remplacer ce layout par les primitives natives d'iPadOS pour que le système gère navigation, rotation, multitâche et inspecteur. L'iPhone ne change pas.

Direction choisie : **hybride**. Barre d'onglets en haut qui se transforme en barre latérale (style iPadOS 18 et suivants), contenu propre à chaque onglet.

Approche choisie : **A, coquille iPad séparée**. Une racine dédiée à l'iPad, choisie sur l'appareil. Les approches écartées sont une racine partagée iPhone/iPad (le partage est justement la source des bugs actuels) et une réparation ciblée du split fait main (elle garde la cause racine).

Cible : iOS 18.0 (`project.yml`). `TabView` avec `.sidebarAdaptable`, `NavigationSplitView` et `.inspector` sont tous disponibles.

## 2. Structure et navigation

### 2.1 Racine

`FondationMobileApp` choisit la racine sur l'appareil :

- `UIDevice.current.userInterfaceIdiom == .pad` : `PadRoot`.
- Sinon : `MobileNativeRoot`, inchangé.

Le choix ne dépend plus de la size class. Une rotation ou un redimensionnement de fenêtre ne reconstruit donc jamais l'arbre de vues.

### 2.2 Onglets

`PadRoot` contient un `TabView(selection:)` avec `.tabViewStyle(.sidebarAdaptable)` :

| Onglet | Contenu |
|---|---|
| Chats | Une `TabSection` par projet dans la barre latérale, repliable, avec ses fils récents |
| Bots | Liste des bots et page bot |
| Pull requests | Respecte le réglage "Navigation tabs" |
| Issues | Respecte le réglage "Navigation tabs" |
| Usage | Page simple |
| Réglages | Épinglé en bas de la barre latérale |

Un bouton **New chat** est présent dans la barre d'outils de chaque onglet (raccourci `⌘N`).

En plein écran large, la barre d'onglets est en haut et l'utilisateur peut la basculer en barre latérale avec le bouton système. En fenêtre étroite (Slide Over, petite fenêtre Stage Manager), le système passe seul en barre compacte. Aucun de ces comportements n'est codé à la main.

Le réglage "Navigation tabs" (`fondation.mobile.hiddenTabs`, `MobileScreensNavigationSections`) masque les onglets optionnels. L'écran "All sections are hidden" (`MobileScreensWorkspaceNoTabs`) reste le cas où Chats est masqué aussi.

### 2.3 Listes et détails

Chaque onglet qui a une liste et un détail utilise `NavigationSplitView(sidebar:detail:)` avec une `selection` liée :

- la ligne ouverte est surlignée par le système ;
- le bouton de colonne est le bouton natif, jamais un bouton flottant sur le titre ;
- en fenêtre compacte, le split se replie en pile et le retour arrière est natif.

### 2.4 Modèle de navigation

Un `@Observable final class PadNavigationModel` porte l'état de navigation d'une scène :

- onglet courant ;
- sélection par onglet (fil, bot, PR, issue, page de réglages) ;
- pile du détail par onglet ;
- état de l'inspecteur par fil (voir 3.2).

Il vit en `@State` dans la scène. Il survit donc à la rotation et chaque fenêtre a le sien.

Les entrées externes écrivent dans ce modèle, au lieu des `onReceive` dispersés dans la racine iPhone : deep links (`onOpenURL`, `W4PromptLinks`, `MobileAppShortcuts`), notifications push, `mobileScreensPush`, `mobileScreensReplace`, `mobileB2PushThread`, `mobileReplaceThread`, `mobilePRStartThread`, `mobileScreensProjectAdded`, `fondationThreadNotFound`. Le routage est une fonction pure du modèle (`PadNavigationModel.route(_:)`), testable sans vue.

### 2.5 Accueil

Sans fil sélectionné, le détail de Chats affiche le composer "nouveau chat" (l'accueil actuel `MobileHomeScreen`), centré, avec une largeur maximale d'environ 720 pt. Il ne montre pas d'écran vide "Select a thread". Sans environnement connecté, il affiche "No environments connected" et "Add environment" (comportement actuel de `MobileScreensWorkspaceEmptyDetail`).

## 3. Fil et inspecteur

### 3.1 Écran de fil

Le fil sur iPad est une nouvelle vue `PadThreadScreen`. Elle réutilise les morceaux de `MobileShellView` (timeline, composer, logique d'envoi, dictée, pièces jointes) mais pas son layout. Le `GeometryReader` et le `ZStack` d'overlays de `MobileShell` restent réservés à l'iPhone. Si des morceaux ne sont pas encore extractibles, le lot 2 les sort de `MobileShell.swift` dans des vues séparées, sans changer leur comportement sur iPhone.

Barre d'outils native :

- titre du fil, avec projet et branche en sous-titre ;
- à droite : sélecteur de modèle (`Menu` natif), Details, bouton Inspecteur (`sidebar.right`).

Timeline et composer :

- colonne de lecture centrée, largeur maximale d'environ 760 pt, même inspecteur fermé sur un iPad 13 pouces ;
- composer en bas de cette colonne, même largeur ;
- `⌘↩` envoie, `Esc` interrompt le tour en cours ;
- `dropDestination` sur toute la colonne pour les fichiers glissés depuis Fichiers ou une autre app.

Le terminal plein écran (route `.terminal`) reste une page poussée dans le détail, jamais un overlay.

### 3.2 Inspecteur

L'inspecteur est un `.inspector(isPresented:)` natif, déclaré une seule fois par fil :

- contenu : `MobileRightPanel` existant en mode `docked`, avec les 7 surfaces de `MobileSurface` (Diff, Files, Terminal, PR & Issues, Browser, Devices, Side Chat), choisies par un `Picker` segmenté en tête ;
- largeur : `.inspectorColumnWidth(min: 320, ideal: 400, max: 720)`. Le redimensionnement est celui du système. `MobileScreensPaneDivider` n'est plus utilisé sur iPad ;
- en fenêtre étroite, le système présente l'inspecteur en feuille. Il n'y a plus de branche `isPad && !docked` ;
- le fil dans l'inspecteur (`MobileScreensInspectorThreadPane`) devient le contenu de la surface Side Chat. Le deuxième chemin (`MobileScreensInspectorThread.shared`) est retiré sur iPad ;
- l'état (ouvert, surface) est enregistré par fil dans `PadNavigationModel`.

Raccourcis : `⌘⌥I` ouvre ou ferme l'inspecteur, `⌘⌥1` à `⌘⌥7` choisissent une surface.

### 3.3 Popovers

Le sélecteur de modèle, Details et le plateau de pièces jointes deviennent des `.popover` ancrés à leur bouton. Les voiles plein écran invisibles et les `padding` calculés à partir de la largeur disparaissent.

## 4. Autres onglets

### 4.1 Bots

- `NavigationSplitView` : `MobileBotsList` en colonne, page bot en détail.
- La page bot est la version large actuelle de `MobileBotPage` (onglets Today, Journal, Conversation, Settings). La branche compacte morte de `regularBody` est retirée. L'iPhone garde `MobileBotPhonePage`.
- La persona s'enregistre automatiquement comme sur iPhone. Le bouton Save de l'onglet Settings iPad est retiré, pour avoir un seul comportement.

### 4.2 Pull requests et Issues

- Liste filtrée en colonne, `MobilePRDetail` (ou le détail d'issue) en détail, ligne ouverte surlignée.
- "Start a thread" depuis une PR passe par `PadNavigationModel` : onglet Chats, sélection du nouveau fil ou du brouillon, puis insertion du texte. Le `DispatchQueue.main.asyncAfter(deadline: .now() + 0.8)` actuel est remplacé par une insertion déclenchée quand le composer du fil est prêt.

### 4.3 Réglages et Usage

- Réglages : `NavigationSplitView`, catégories en colonne, page en détail, ligne active surlignée.
- Usage : page simple, sans split.

## 5. Multitâche, fenêtres, clavier, erreurs

### 5.1 Multitâche

- Split View, Slide Over et Stage Manager passent tous par la size class et la géométrie de la fenêtre. Aucune vue du périmètre iPad ne lit `UIScreen.main`. Les appels restants dans ce périmètre sont remplacés.
- La rotation et le redimensionnement conservent le fil ouvert, la sélection, le brouillon du composer et l'état de l'inspecteur.

### 5.2 Fenêtres multiples

- Chaque scène a son propre `PadNavigationModel`. Deux fenêtres peuvent afficher deux fils différents. Le store réseau (`store`) reste partagé.
- "Ouvrir dans une nouvelle fenêtre" est proposé dans le menu contextuel d'une ligne de fil, et une ligne de fil peut être glissée hors de l'app (`openWindow` avec une valeur de fil, ou `NSUserActivity`).
- Les feuilles "Save or share" et les autres présentations UIKit partent de la scène active, jamais de la première scène trouvée (audit UI du 2026-12-17).

### 5.3 Clavier et pointeur

Minimum livré :

- `⌘N` nouveau chat, `⌘F` recherche dans la liste, `⌘1` à `⌘6` onglets, `⌘⌥I` inspecteur, `⌘↩` envoyer ;
- `.hoverEffect` sur les lignes et les boutons ;
- menus contextuels sur les lignes de liste.

### 5.4 Erreurs

- `MobileScreensRenderGuard` reste autour de la colonne liste, du détail et de l'inspecteur, avec les sorties "Open settings" et "Close inspector".
- Un fil introuvable affiche `MobileThreadBUnavailableScreen` dans le détail. La sélection de l'onglet est effacée.

## 6. Livraison

Cinq lots. Chaque lot compile et laisse l'iPad utilisable. Un drapeau `fondation.pad.newShell` (vrai par défaut dès le lot 1, modifiable en DEBUG seulement) permet de revenir à l'ancien iPad pour comparer, jusqu'au lot 5.

1. **Coquille** : `PadRoot`, `PadNavigationModel`, `TabView` `.sidebarAdaptable`, routage des entrées externes vers le modèle. Les onglets affichent les écrans existants.
2. **Chats et fil** : split Chats, sections projets, accueil composer, `PadThreadScreen` (barre d'outils, colonne de lecture, composer, popovers).
3. **Inspecteur** : `.inspector` avec les 7 surfaces, Side Chat fusionné, état par fil.
4. **Autres onglets et multitâche** : Bots, PRs, Issues, Réglages, Usage, fenêtres multiples, raccourcis, hover.
5. **Nettoyage** : suppression de `MobileScreensIPadChatsSplit`, `MobileScreensSidebarToggleButton`, `MobileScreensSidebarToggleItem`, `MobileScreensPaneDivider` et `MobileScreensInspectorDivider` (s'ils ne servent plus), `MobileDockInset` côté iPad, des branches `isPad` et `MobileScreensIPad.split` de `MobileShell.swift`, `MobileNativeRoot.swift` et `MobileNativeTabs.swift`, du drapeau, et des clés `fondation.ipad.*`. Vérification que l'iPhone ne change pas.

## 7. Tests

- **Unitaires** sur `PadNavigationModel` : routage de chaque entrée externe, sélection par onglet, fil introuvable, état de l'inspecteur par fil, deux modèles indépendants.
- **Parcours sur le simulateur `iPad`** à chaque lot, avec les outils device : paysage, portrait, rotation avec un fil et l'inspecteur ouverts, Split View 1/3 et 2/3, petite fenêtre Stage Manager, deux fenêtres sur deux fils. Captures avant et après jointes au rapport du lot.
- **Non-régression iPhone** à chaque lot : build et parcours court (accueil, fil, panneau de travail) sur le simulateur `iPhone`.
- Les simulateurs sont arrêtés à la fin de chaque session de test.

## 8. Critères de réussite

- Aucune vue iPad ne dépend de `GeometryReader` pour son layout principal, ni de `UIScreen.main`.
- Rotation et redimensionnement de fenêtre conservent le fil, la sélection, le brouillon et l'inspecteur.
- La ligne ouverte est toujours surlignée dans chaque liste.
- Aucun bouton ne recouvre un titre. Aucun overlay plein écran invisible.
- Le bilan de lignes du code iPad est négatif, hors nouveaux fichiers `Pad*`.

## 9. Hors périmètre

- Refonte visuelle des écrans eux-mêmes (thème, typographie, couleurs). Les couleurs en dur du périmètre iPad relevées par l'audit sont seulement remplacées par les jetons existants quand le fichier est touché.
- Application Mac, application iPhone.
- Apple Pencil.

## 10. Risques

- **Extraction de `MobileShellView`** (2 743 lignes) : le lot 2 doit sortir timeline et composer sans changer l'iPhone. Mitigation : extraction sans changement de comportement d'abord, parcours iPhone avant de brancher l'iPad.
- **`TabSection` par projet** : beaucoup de projets ou de fils peuvent alourdir la barre latérale. Mitigation : limiter aux fils récents par projet, avec une ligne "Tous les fils" qui ouvre la liste complète.
- **`.inspector` et `NavigationSplitView`** : sur iOS 18, l'inspecteur doit être attaché au détail, pas au split, pour ne pas couvrir la colonne liste. À vérifier au lot 3.
