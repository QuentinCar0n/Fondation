package app.fondation.android.ui.thread

import androidx.compose.runtime.getValue
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.data.LocalSettings
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.composer.DraftKey
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Route

/** The thread screen, its timeline and the rows of every item (THREAD, TL, ITEM). */
val ThreadArea = Area("thread") {
    screen<Route.Thread> { route ->
        val state by navigator.shell.state.collectAsStateWithLifecycle()
        val settings = LocalSettings.current
        // The first page of the detail column has the list beside it: nothing to go back to.
        val alone = LocalTablet.current && state.selection == route && state.chats.count { it != Route.ChatsList } == 1
        val back = if (alone) null else navigator::back
        if (route.threadId in state.unavailable) ThreadNotFoundScreen(graph, route.threadId, navigator, back)
        else {
            val vm = areaViewModel { ThreadViewModel(it.repository, SavedStateHandle(mapOf(THREAD_ID_KEY to route.threadId)), settings, it.daemon, it.drafts.of(DraftKey(route.threadId)), it.outbox, it.machineCatalog, it.media) }
            ThreadScreen(vm, navigator, graph, onBack = back)
        }
    }
    threadRows()
    threadSlots()
    threadMenu()
}
