package app.fondation.android.ui.chats

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsGroup
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** The list of chats, on its page and in the sidebar, and what it opens (CHATS). */
val ChatsArea = Area("chats") {
    screen<Route.ChatsList> { ChatsScreen(areaViewModel { ChatsViewModel(it.repository) }, navigator) }
    screen<Route.CustomSnooze> { Placeholder(stringResource(R.string.title_snooze), it) }
    screen<Route.ArrangeThreads> { Placeholder(stringResource(R.string.title_arrange_threads), it) }
    settingsPage(
        SettingsPageSpec("Archive", R.string.title_archived_chats, Sym.Archive, SettingsGroup.App, 50) { Placeholder(stringResource(R.string.title_archived_chats)) },
    )
}
