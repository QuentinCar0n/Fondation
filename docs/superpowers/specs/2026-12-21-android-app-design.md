# Fondation Android : app, vague 1

Date : 2026-12-21. Statut : design validé en conversation, spec à relire.
Sous-projet 2 du spec `2026-12-20-android-windows-core-design.md`. Dépend du sous-projet 1 (`crates/fondation-client-core`, branche `feat/client-core`).

## 1. Objectif

Une app Android en Kotlin, construite sur le cœur client commun, qui atteint la parité avec l'app iPhone en trois vagues. Ce spec détaille la vague 1 : le cœur d'usage, assez pour piloter une machine Fondation depuis un téléphone Android. La v1 publique ne sort qu'une fois les trois vagues livrées.

### Décisions prises

| Sujet | Décision |
|---|---|
| Version minimale | Android 12 (`minSdk` 31), `targetSdk` 36 |
| Architecture | Une app, une activity, Jetpack Compose, Navigation Compose |
| État | Un ViewModel par écran, `StateFlow` alimentés par les observateurs du cœur |
| Injection | À la main (un objet `AppGraph`), pas de Hilt en vague 1 |
| Design | Material 3 Expressive, accents indigo Fondation, couleurs dynamiques désactivées |
| Push | FCM, expéditeur HTTP v1 ajouté à `services/account` |
| Développement | Uniquement sur `fondev-linux`, jamais sur le Mac |

### Critères de réussite

- L'app s'installe sur l'émulateur de `fondev-linux`, s'appaire à un vrai `fondationd` et fait un tour complet : envoi d'un message, texte en direct, approbation, réponse finale.
- La connexion par compte Fondation Connect marche contre le service de compte en mode test.
- Un push FCM arrive sur l'émulateur quand une approbation est demandée.
- Les tests unitaires et les tests UI passent en CI.

## 2. Structure du code

```
android/
  settings.gradle.kts         modules :app et :core-bindings
  core-bindings/              module existant (bindings uniffi Kotlin)
    src/main/jniLibs/<abi>/   libfondation_client_core.so, produit par cargo-ndk
  app/
    src/main/kotlin/app/fondation/android/
      FondationApp.kt         Application, crée AppGraph
      AppGraph.kt             FondationRepository, PushRegistrar, préférences
      MainActivity.kt         une seule activity, NavHost
      data/                   FondationRepository, mappers FFI vers modèles UI
      ui/theme/               couleurs, typographie, formes Fondation
      ui/home/  ui/chats/  ui/thread/  ui/pairing/  ui/machine/
      push/                   FondationMessagingService (FCM)
```

- `core-bindings` devient une bibliothèque Android (AAR) qui embarque la `.so` Rust pour `arm64-v8a` et `x86_64`. Le script `scripts/client-core/build-android.sh` lance `cargo ndk` puis régénère les bindings. Cela clôt le point « Empaquetage AAR et `jniLibs` » reporté par le sous-projet 1.
- Le test de fumée JVM existant (`SmokeTest.kt`) reste.

## 3. Couches

- `FondationRepository` est un singleton qui détient l'unique `FondationClient` du cœur (un client par dossier de données, règle du sous-projet 1). Le dossier de données est `context.filesDir/fondation`.
- Le repository s'abonne aux observateurs du cœur (état de connexion, shell, timeline du fil ouvert) et les expose en `StateFlow`. Les rappels du cœur arrivent sur un thread natif : le repository les pousse dans les flows sans toucher à l'UI.
- Les commandes (envoyer, créer, répondre, interrompre) sont des fonctions `suspend` qui appellent les fonctions async du cœur. Les erreurs `ClientError` sont traduites en messages UI dans le repository, pas dans les écrans.
- Chaque écran a un ViewModel qui combine les flows du repository en un seul état d'écran immuable.

## 4. Écrans de la vague 1

La navigation reprend celle de l'iPhone.

1. **Accueil** : champ de saisie centré façon Perplexity, choix du projet, avatar en haut qui ouvre la liste complète. Envoyer crée une conversation et ouvre le fil.
2. **Liste des conversations** : groupée par projet, état de chaque fil (en cours, en attente d'approbation, terminé), tirer pour rafraîchir.
3. **Fil** : timeline avec texte en direct, cartes d'approbation et de question dans le fil, composer en bas, bouton stop pendant un tour. Les éléments venus du cache s'affichent tout de suite, puis se mettent à jour.
4. **Appairage** : deux chemins.
   - Réseau local : scan d'un QR avec CameraX et ML Kit, ou saisie du code. L'appairage attend l'approbation sur la machine (réponse 202).
   - Fondation Connect : e-mail, code reçu par e-mail, choix de la machine dans `account_machines`, puis `attach_via_connect`.
5. **Machine et compte** : machine connectée, état de la connexion, déconnexion (`account_sign_out`).

Les états de connexion `SignInRequired`, `Revoked` et `AccountRootChanged` renvoient vers l'appairage avec un message clair.

## 5. Push FCM

- `services/account` gagne `internal/fcm`, un expéditeur FCM HTTP v1, à côté de `internal/apns`. `push.go` choisit l'expéditeur selon la plateforme du jeton (`ios` ou `android`).
- Le compte de service Firebase est un secret du Key Vault du service de compte, passé à l'app conteneur comme les clés APNs. Rien dans le dépôt.
- L'app enregistre son jeton FCM avec `register_push_token("android", token, false)` après chaque connexion et à chaque nouveau jeton.
- Une notification ouvre le fil concerné.
- Prérequis à fournir par Quentin : un projet Firebase, le fichier `google-services.json` de l'app (rangé hors dépôt, injecté en CI par un secret) et le JSON du compte de service.

## 6. Tests

- **Unitaires** : ViewModels et repository contre un faux client qui implémente la même interface que le client uniffi. Lancés sur la JVM.
- **UI** : tests Compose sur l'émulateur Android de `fondev-linux` (KVM, virtualisation imbriquée de la D8s_v4), contre un vrai `fondationd` lancé sur la même VM. Un test par écran de la vague 1, plus le scénario complet du critère de réussite.
- **Service de compte** : tests Go de l'expéditeur FCM contre un faux serveur HTTP.
- **CI** : nouveau job `android-app` (build, tests unitaires, `assembleDebug`). Les tests UI sur émulateur tournent sur `fondev-linux`, pas en CI, en vague 1.

## 7. Vagues suivantes

- **Vague 2** : réglages, bots, pièces jointes, dictée sur l'appareil (`SpeechRecognizer`).
- **Vague 3** : widgets Glance, Health Connect, notifications Live Updates (Android 16), bureau à distance (MediaCodec).

Chaque vague a son propre plan.

## 8. Hors périmètre de la vague 1

Publication sur le Play Store, signature de release, tablettes et pliables (mise en page adaptative en vague 2), mode hors ligne au-delà du cache du cœur.

## 9. Risques

- **KVM sur la VM** : si l'émulateur n'accélère pas sur la D8s_v4, on passe les tests UI sur un appareil Firebase Test Lab ou sur un émulateur ARM plus lent.
- **Rappels natifs** : un rappel du cœur qui bloque gèle le cœur. Le repository ne fait que pousser dans un flow et rend la main.
