package app.fondation.android.ui.bots

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Bots and their pages (BOT). */
val BotsArea = Area("bots") {
    screen<Route.Bots> { Placeholder(stringResource(R.string.title_bots), it) }
    screen<Route.Bot> { Placeholder(stringResource(R.string.title_bot), it) }
    screen<Route.BotIssue> { Placeholder(stringResource(R.string.title_how_to_fix), it) }
}
