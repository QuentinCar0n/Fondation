package app.fondation.android.ui.help

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.pairing.PairingRoute
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsGroup
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** Welcome, What's New, help pages (HELP). */
val HelpArea = Area("help") {
    // The first launch goes straight to pairing until the welcome is built.
    screen<Route.Welcome> { PairingRoute(null) }
    screen<Route.WhatsNew> { Placeholder(stringResource(R.string.title_what_s_new), it) }
    screen<Route.HelpArticle> { Placeholder(stringResource(R.string.title_help), it) }
    settingsPage(SettingsPageSpec("Help", R.string.title_help, Sym.Question, SettingsGroup.More, 20) { Placeholder(stringResource(R.string.title_help)) })
}
