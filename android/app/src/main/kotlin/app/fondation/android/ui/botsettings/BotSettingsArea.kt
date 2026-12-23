package app.fondation.android.ui.botsettings

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Settings of a bot, team rooms, new bot (BOTSET). */
val BotSettingsArea = Area("botsettings") {
    screen<Route.NewBot> { Placeholder(stringResource(R.string.title_new_bot), it) }
    screen<Route.BotSettings> { Placeholder(stringResource(R.string.title_bot_settings), it) }
    screen<Route.BotSettingsPage> { Placeholder(stringResource(R.string.title_bot_settings), it) }
    screen<Route.BotChannels> { Placeholder(stringResource(R.string.title_channels), it) }
    screen<Route.BotFolder> { Placeholder(stringResource(R.string.title_folder), it) }
    screen<Route.BotMachine> { Placeholder(stringResource(R.string.title_new_virtual_machine), it) }
    screen<Route.BotTeam> { Placeholder(stringResource(R.string.title_team_room), it) }
}
