package app.fondation.android.ui.projects

import android.content.Intent
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.ScreenScope
import app.fondation.android.ui.shell.Route
import uniffi.fondation_client_core.CloneTarget

/** Adding a project and moving a thread to one (PROJ). */
val ProjectsArea = Area("projects") {
    screen<Route.AddProject> { AddProjectScreen(areaViewModel { SourceViewModel(it.repository, it.daemon) }, navigator) }
    screen<Route.AddProjectMove> { AddProjectScreen(areaViewModel { SourceViewModel(it.repository, it.daemon) }, navigator, it.threadId) }
    screen<Route.NewProject> { NewProjectScreen(areaViewModel { NewProjectViewModel(it.repository, it.daemon) }, navigator) }
    screen<Route.LocalFolder> { FolderPage(FolderUse.Add, it.path.orEmpty()) }
    screen<Route.WorkspaceFolder> { FolderPage(FolderUse.Workspace(it.threadId, it.changeProject)) }
    screen<Route.CloneDestination> { FolderPage(FolderUse.Clone(CloneTarget(it.source, it.title, it.name), it.threadId)) }
    screen<Route.CloneRepository> { route ->
        LookupScreen(areaViewModel { LookupViewModel(it.daemon, route.github) }, route.github, navigator) { navigator.open(Route.CloneDestination(it.url, it.title, it.name, route.threadId)) }
    }
    overlay("app-access", order = 60) {
        val pending by graph.appAccess.collectAsStateWithLifecycle()
        val context = LocalContext.current
        pending?.let { s ->
            FondationAlert(
                stringResource(R.string.project_access_title, s.app, s.owner), stringResource(R.string.project_access_detail, s.repository), { graph.appAccess.value = null },
                listOf(AlertButton(stringResource(R.string.project_access_install)) { runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(s.installUrl))) } }),
                stringResource(R.string.project_access_later),
            )
        }
    }
}

@androidx.compose.runtime.Composable
private fun ScreenScope.FolderPage(use: FolderUse, start: String = "") =
    FolderScreen(areaViewModel { g -> FolderViewModel(g.repository, g.daemon, use, start) { g.appAccess.value = it } }, use, navigator)
