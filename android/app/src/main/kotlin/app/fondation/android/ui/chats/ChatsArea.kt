package app.fondation.android.ui.chats

import androidx.compose.ui.res.stringResource
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.R
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.LocalSettings
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsGroup
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import kotlinx.coroutines.launch

/** The list of chats, on its page and in the sidebar, and what it opens (CHATS). */
val ChatsArea = Area("chats") {
    screen<Route.ChatsList> {
        val settings = LocalSettings.current
        ChatsScreen(areaViewModel { ChatsViewModel(it.repository, it.daemon, settings) }, navigator)
    }
    screen<Route.CustomSnooze> { route ->
        // The list asks for its own, to offer Undo after it; this one is for the other screens.
        val vm = areaViewModel { SnoozeViewModel(it.repository, it.daemon) }
        CustomSnooze({ vm.snooze(route.threadIds, it); navigator.back() }, navigator::back)
    }
    screen<Route.ArrangeThreads> { Placeholder(stringResource(R.string.title_arrange_threads), it) }
    settingsPage(
        SettingsPageSpec("Archive", R.string.title_archived_chats, Sym.Archive, SettingsGroup.App, 50) {
            ArchivedChatsScreen(areaViewModel { ArchivedChatsViewModel(it.repository, it.daemon) }, navigator::back)
        },
    )
}

/** Snoozes from a screen that is not the list. */
class SnoozeViewModel(private val repo: FondationRepository, api: DaemonApi) : ViewModel() {
    private val actions = ChatActions(api)
    fun snooze(ids: List<String>, until: Long) {
        viewModelScope.launch { actions.snooze(ids.associateWith { until }); repo.call { refreshShell() } }
    }
}
