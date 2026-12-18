# Consolidation des branches et E2E complet (2026-12-17)

## Branches

Toutes les branches de travail sont fusionnées dans `feat/bots`. `ci/batch-6` et `ci/batch-7`
n'apportent rien : leurs parents sont déjà dans l'historique. La branche locale `main` pointe sur
le même commit que `feat/bots`. Rien n'est poussé sur `origin`.

`apple/Packages/FondationClientCoreFFI/` (163 Mo de binaires, référencés nulle part) reste non suivi.

## Points reportés de l'étape 2 (phase 0)

- `Welcome.granted_scopes` vient de l'autorisation de la connexion (`FONDATION_CONNECTION_SCOPES`).
- Le frame WebSocket `Dispatch` applique les mêmes refus que `/api/dispatch` (portées, salon
  d'équipe, déplacement d'espace de travail, transfert de fil).
- `EnvironmentDescriptor.extensions` : liste structurée `{ id, version }`, additive (Rust et Swift).

## Contrôle de la taille des fichiers

`scripts/check-file-size.sh` passe sans erreur : le code ajouté aux fichiers trop longs a été
déplacé dans des fichiers dédiés.

## Banc E2E, voie nightly, mode Direct

Rapport : `design/e2e/2026-12-17-nightly-final/report.md`. Durée 55,9 min.

**38 PASS, 0 FAIL, 1 FLAKY, 4 BLOCKED** sur 43 (premier passage : 31 PASS, 8 FAIL).

- BLOCKED : A2, A3, A4, E6. Ils demandent le mode appairage (`--pairing`).
- FLAKY : C1. Au premier essai, le tour n'est pas parti ; il passe au second essai.
- Propagation Mac vers iPhone : p95 549 ms (29 mesures).
- Mémoire au repos (30 min) : daemon -21 %, Mac -4 %.

### Défauts de l'app trouvés et corrigés

- D3 : un retour à un checkpoint réaffichait les messages coupés. Le client ignorait
  `thread_truncated`.
- C5 : un tap sur une notification faisait planter l'app iOS. La complétion du délégué async
  partait hors du thread principal.
- C5 : un fil qui démarrait et demandait une approbation entre deux relevés ne notifiait jamais.
- C5 : la Live Activity était redemandée toutes les 2 s en arrière-plan, sans succès possible.
- G1 : à la taille AX5, la puce des appareils du composer iOS était tronquée.
- Revue UI (iOS et Mac) : points ouverts prioritaires des audits UI (commit f9233c0).

### Défauts du banc corrigés

- B7 : le daemon jetable n'enregistrait pas le second agent de test. Le pilote Mac cherche aussi
  le modèle dans le champ de recherche.
- C4 : l'oracle lisait mal une décision objet.
- C5 : notifications autorisées sur le simulateur ; Mac masqué, sinon l'iPhone se tait (voulu) ;
  titre unique par essai.
- G1, G2 : même dette assumée que G3 (tailles de police fixes, spec section 11).
- G4 : le texte tapé héritait de la touche cmd du raccourci précédent.

## Restes à traiter

1. **Sécurité (A4)** : un lien d'appairage « lecture seule » donne un accès complet. Les tickets à
   portée réduite sont émis mais jamais utilisés : le listener HTTP n'a pas de jeton par client.
   Il faut une décision : jetons par client, ou masquer le choix des portées jusque-là.
2. A3 : il manque une route de test `FONDATION_SCREEN=pair` sur iOS.
3. C1 : instable au premier essai, à surveiller.
4. Sessions explore (P3, P4) : l'agent n'a pas eu le droit d'appeler `ui.mjs` dans sa session non
   interactive. À régler dans la configuration du banc.
5. Dynamic Type sur iOS : dette assumée (tailles fixes), toujours ouverte.
6. Points restants des audits UI : voir `docs/audits/` (iOS 3b, 6b, 7, 8a, 8b, 8c, 9, 10b, 10d ;
   Mac 4a, 6, 7, 9c, 10a). 8c (« All environments ») est une coupe produit possible.
