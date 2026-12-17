# Preuves visuelles — Today (bots proactifs)

- `today-mac-light.png`, `today-mac-dark.png` : page d'un bot sur Mac, onglet Today, avec un flux d'exemple.
  Rendu hors écran (NSHostingView) du vrai `BotTodayTab.swift` ; `BotTabBar`, `BotSidebarRow`,
  `BotAvatar` et `BotStatusDot` sont extraits tels quels de `BotPage.swift` et `BotsSidebarSection.swift`.
  Aucun démon : le store pointe vers un port fermé.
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
