# Grille UI Fondation (spec section 7)

Note chaque capture de 0 (absent) à 1 (partiel) à 2 (atteint) sur chaque critère. Un critère qui ne s'applique pas à l'écran vaut 2.

## Ce qu'on prend aux clients d'agents de code
- U1 Colonne de conversation centrée, largeur de lecture limitée (environ 720 pt sur Mac). Rien ne s'étale sur toute la fenêtre.
- U2 Le composer est l'objet principal : toujours au même endroit, modèle et mode dans le composer. Un seul champ, contrôles compacts dessous.
- U3 Le travail de l'agent est replié par défaut (« Worked for 30 s, 2 commandes, 1 fichier »). Pas de mur de lignes d'outils.
- U4 Diffs en ligne, lisibles, accès au diff complet en un geste.
- U5 Approbations et plans en cartes dans le fil, deux boutons clairs.
- U6 Barre latérale de fils avec statut d'un coup d'œil (Working, Waiting, Done) et machine.
- U7 Clavier d'abord sur Mac (raccourcis visibles ou évidents).
- U8 Chrome minimal : pas de barres d'outils chargées, monospace réservé au code.
- U9 iPhone pensé pour suivre et décider : liste, fil, approbation en trois écrans au plus.

## La touche Soma
- S1 Un seul accent (indigo SomaUI), seulement pour l'action principale et l'état actif.
- S2 Fonds groupés du système ; mode sombre de page #09090a, plat. Pas de dégradé, de lueur ni d'ombre décorative.
- S3 Titres en gras, chiffres arrondis en gras, Dynamic Type partout (rien de coupé en grande taille).
- S4 Animations sobres (non visible sur une capture : 2 sauf indice contraire).
- S5 Seulement le texte nécessaire : pas de sous-titre ni de texte qui explique l'UI.
- S6 Ton humain et court dans les messages, jamais de JSON ni de code d'erreur brut.
- S7 Icônes SF Symbols noires ou grises, une seule graisse, pas d'icône colorée.

## Règles de décembre 2026
Décidées par le propriétaire entre le 19 et le 21 décembre 2026. Elles priment sur les lignes plus haut quand elles se contredisent (S2 : le fondu de l'en-tête est voulu).

- N1 Aucune police à empattement, nulle part. Titres en SF Pro Display ou Rounded.
- N2 En-têtes transparents avec un fondu vers le haut ; rien d'opaque. Autour du composer, fond simple et transparent.
- N3 Le composer ne montre au repos que +, le modèle, le micro et l'envoi. Le reste est derrière + ou un menu. Rien n'est supprimé, seulement déplacé.
- N4 Boutons d'icône ronds en Liquid Glass, cible tactile d'au moins 44 pt.
- N5 iPhone : pas de barre d'onglets sur le nouveau chat ni dans une discussion ; elle est là sur la liste complète, PR / Issues et Usage.
- N6 L'adresse e-mail du compte n'apparaît jamais dans un en-tête ni dans une liste.
- N7 Un seul nom par chose dans toute l'app (« Computers », « Archived chats »). Textes de l'app en anglais, sans tiret cadratin.
- N8 Une discussion s'ouvre autour du champ de saisie et s'y referme. Deux titres ne se superposent jamais. Reduce Motion donne un simple fondu ou le glissement standard.
- N9 Une question ou une approbation en attente est toujours visible et répondable, à la plus grande taille de texte aussi. Une seule réponse part.
- N10 Un seul bouton Retour, toujours là, et le balayage depuis le bord marche aussi.
- N11 Un clic ou un appui répond tout de suite : jamais de page vide, jamais de spinner sur des données déjà lues.
- N12 Rien de coupé, rien de superposé, en clair, en sombre et à la plus grande taille de texte.
