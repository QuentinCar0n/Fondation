package app.fondation.android.ui.shell

import androidx.compose.runtime.getValue
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder

/** Screens of the shell itself. */
val ShellArea = Area("shell") {
    screen<Route.NotFound> { NotFoundScreen() }
    screen<Route.AddProjectMoved> { ThreadMovedScreen(it) }
    screen<Route.ChooseProject> {
        val vm = areaViewModel { ChooseProjectViewModel(it.repository, it.daemon) }
        val share by graph.share.current.collectAsStateWithLifecycle()
        val shell = navigator.shell
        ChooseProjectScreen(vm, navigator, onBack = if (LocalTablet.current) null else navigator::back, share = share?.subtitle) { projectId ->
            // The attachments area takes the files; the text goes in the composer at once.
            val taken = graph.share.take()
            shell.openDraft(projectId, taken?.text?.let { PendingInsert(null, projectId, it) })
        }
    }
    screen<Route.SettingsPage> { route ->
        val page = app.fondation.android.ui.registry.LocalAreas.current.settingsPage(route.id)
        if (page != null) page.content(this) else Placeholder(stringResource(R.string.route_not_found), route)
    }
}
