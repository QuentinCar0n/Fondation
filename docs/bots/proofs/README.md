# Preuves visuelles — Today (bots proactifs)

- `today-mac-light.png`, `today-mac-dark.png` : page d'un bot sur Mac, onglet Today, avec un flux d'exemple.
  Rendu hors écran (NSHostingView) du vrai `BotTodayTab.swift` ; `BotTabBar`, `BotSidebarRow`,
  `BotAvatar` et `BotStatusDot` sont extraits tels quels de `BotPage.swift` et `BotsSidebarSection.swift`.
  Aucun démon : le store pointe vers un port fermé.
- `today-mac-app-dark.png` : la vraie app Mac (build Debug), page du bot, onglet Today, données de
  `harness/sample_daemon.py`. Copie de l'app avec un autre identifiant (`com.ultra.fondation.mac.proof`,
  signée ad hoc) pour ne pas partager les préférences de l'app installée ; lancée depuis un dossier
  temporaire avec `FONDATION_DAEMON_URL=http://127.0.0.1:50999 FONDATION_BOT=bot_a
  FONDATION_BOT_TAB=today FONDATION_RIGHT=0`, capturée avec `screencapture -l <fenêtre>`.
- `today-iphone-dark.png`, `today-iphone-swipe.png` (balayage Snooze / Done sur une relance),
  `today-iphone-undo.png` (rond de la relance touché : barre « Marked done · Undo », l'action part
  au Mac 5 s plus tard), `today-iphone-coming-up.png` : page d'un bot sur iPhone (simulateur iOS 27.2, build Debug),
  segment Today. L'app iOS n'a qu'une apparence sombre : pas de variante claire.
  Données d'exemple servies par `harness/sample_daemon.py` (127.0.0.1:50999, pas un démon : seules
  les routes lues par la page répondent). Lancement :
  `-FONDATION_DAEMON_URL http://127.0.0.1:50999 -FONDATION_SCREEN bot:bot_a`.

`harness/` contient le paquet de rendu (`Package.swift`, `main.swift`). Pour le relancer : créer
`Sources/TodayProof/`, y lier `BotTodayTab.swift`, y extraire les cinq types ci-dessus dans
`Extracted.swift`, remplacer `<worktree>` dans `Package.swift`, puis `swift run TodayProof <dossier>`.
