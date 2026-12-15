# GitHub App de Fondation (connexion par code d'appareil)

Fondation peut se connecter à GitHub avec sa propre GitHub App, l'équivalent de « T3 Code for GitHub ».
Les requêtes GitHub passent alors par le jeton de l'app dans les dépôts où elle est installée, avec un
quota bien plus élevé qu'un jeton personnel ou que `gh auth login`.

L'app n'existe pas encore : c'est à toi de la créer sur github.com, une seule fois. Fondation n'en crée
jamais et n'envoie aucun secret : le flux par code d'appareil utilise seulement l'identifiant client public.

Tant que rien n'est configuré, Réglages → Source control affiche « GitHub App not configured » avec un
lien vers ce guide, et Fondation continue d'utiliser `gh` ou un jeton personnel (`GH_TOKEN`).

## 1. Créer l'app

1. Ouvre <https://github.com/settings/apps/new> (compte personnel) ou
   `https://github.com/organizations/<org>/settings/apps/new` (organisation).
2. **GitHub App name** : par exemple `Fondation for GitHub`. Le slug (l'URL publique
   `https://github.com/apps/<slug>`) en découle : `fondation-for-github`.
3. **Homepage URL** : n'importe quelle page qui présente l'app (le dépôt de Fondation convient).
4. **Callback URL** : `https://github.com/login/device`. Le flux par code d'appareil n'a pas de
   redirection, mais GitHub exige un champ ; cette valeur n'est jamais appelée par Fondation.
5. Coche **Expire user authorization tokens** (jetons de 8 h, renouvelés par le démon avec le jeton de
   rafraîchissement).
6. Laisse **Request user authorization (OAuth) during installation** décoché.
7. Coche **Enable Device Flow**. Sans cette case, la connexion échoue avec `device_flow_disabled`.
8. **Webhook** : décoche **Active**. Fondation n'écoute aucun webhook de l'app.
9. **Permissions** (minimales, toutes en « Repository permissions » sauf mention) :
   | Permission | Accès | Pourquoi |
   | --- | --- | --- |
   | Contents | Read and write | branches, commits, push d'une PR |
   | Pull requests | Read and write | lire, créer, commenter, fusionner les PR |
   | Issues | Read and write | lire et commenter les issues |
   | Checks | Read-only | état des vérifications d'une PR |
   | Commit statuses | Read-only | statuts des commits |
   | Actions | Read-only | journaux des workflows d'une PR |
   | Metadata | Read-only | obligatoire, coché d'office |
   Aucune permission d'organisation ni de compte n'est nécessaire.
10. **Where can this GitHub App be installed?** : « Any account » pour l'installer sur une
    organisation (le bouton « Install on an organization » de Fondation), sinon « Only on this account ».
11. Clique **Create GitHub App**. Ne génère ni clé privée ni secret client : Fondation n'en a pas besoin.

## 2. Récupérer les trois valeurs

Sur la page de l'app (`https://github.com/settings/apps/<slug>`) :

- **Client ID** : commence par `Iv23…` (ou `Iv1.` pour une ancienne app) ;
- **slug** : la fin de « Public link », `https://github.com/apps/<slug>` ;
- **nom** : le nom affiché, par exemple `Fondation for GitHub`.

## 3. Coller les valeurs dans Fondation

Au choix, du plus simple au plus prioritaire :

1. **Réglages** : Mac, Réglages → Source control → GitHub App → « Configure » ; iOS, Réglages →
   Source control → GitHub → « GitHub App ». Les valeurs vont dans le fichier ci-dessous.
2. **Fichier de config** du démon, `<dossier de données>/github-app.json` (sur Mac,
   `~/Library/Application Support/Fondation/github-app.json`) :

   ```json
   { "clientId": "Iv23liXXXXXXXXXXXXXX", "slug": "fondation-for-github", "appName": "Fondation for GitHub" }
   ```

   Ou par l'API : `curl -X PUT http://127.0.0.1:50338/api/github-app/config -H 'content-type: application/json' -d '{...}'`.
3. **Variables d'environnement** du démon, prioritaires sur le fichier :
   `FONDATION_GITHUB_APP_CLIENT_ID`, `FONDATION_GITHUB_APP_SLUG`, `FONDATION_GITHUB_APP_NAME`.

## 4. Se connecter

Réglages → Source control → GitHub → « Sign in ». Le démon demande un code à GitHub, l'app l'affiche et
le copie : ouvre `https://github.com/login/device`, colle le code et approuve l'app. Le démon attend la
réponse lui-même : la connexion se termine même si tu quittes l'app.

Le jeton utilisateur et le jeton de rafraîchissement vont dans le trousseau de connexion du Mac qui fait
tourner le démon (service `com.ultra.fondation.github-app`, compte `github.com`). Ils ne sont jamais
écrits en clair sur le disque, jamais renvoyés aux apps et jamais journalisés.

« Install on an organization » ouvre `https://github.com/apps/<slug>/installations/new`. Le démon relit
les installations toutes les deux minutes : dans un dépôt couvert, `gh` reçoit le jeton de l'app
(`GH_TOKEN`) ; ailleurs, il garde ton jeton personnel ou ta session `gh`.

Pour retirer l'accès : « Sign out » dans Fondation, puis éventuellement
<https://github.com/settings/apps/authorizations>.

## Routes du démon

| Route | Rôle |
| --- | --- |
| `GET /api/github-app` | état : configurée, connectée, code en attente, repli (`gh`, jeton, aucun) |
| `PUT /api/github-app/config` | enregistre `clientId`, `slug`, `appName` |
| `POST /api/github-app/sign-in` | demande un code d'appareil, lance l'attente côté serveur |
| `POST /api/github-app/sign-in/wait` | attend la fin (`timeoutSecs`, 25 s par défaut) |
| `POST /api/github-app/sign-in/cancel` | annule la connexion en cours |
| `POST /api/github-app/sign-out` | efface le jeton du trousseau |
| `GET /api/github-app/reach?repository=owner/name` | `covered`, `not-covered` ou `signed-out` |
| `GET /api/github-app/guide` | ce guide, en Markdown |
