# Preuves visuelles — Today (bots proactifs)

- `today-mac-light.png`, `today-mac-dark.png` : page d'un bot sur Mac, onglet Today, avec un flux d'exemple.
  Rendu hors écran (NSHostingView) du vrai `BotTodayTab.swift` ; `BotTabBar`, `BotSidebarRow`,
  `BotAvatar` et `BotStatusDot` sont extraits tels quels de `BotPage.swift` et `BotsSidebarSection.swift`.
  Aucun démon : le store pointe vers un port fermé.
- iPhone : pas de PNG. La liste `insetGrouped` est rendue par UIKit et demande un simulateur iOS
  (donc une installation sur un appareil virtuel), ce qui était exclu pour cette passe.

`harness/` contient le paquet de rendu (`Package.swift`, `main.swift`). Pour le relancer : créer
`Sources/TodayProof/`, y lier `BotTodayTab.swift`, y extraire les cinq types ci-dessus dans
`Extracted.swift`, remplacer `<worktree>` dans `Package.swift`, puis `swift run TodayProof <dossier>`.
