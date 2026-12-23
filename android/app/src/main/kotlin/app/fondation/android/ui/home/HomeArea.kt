package app.fondation.android.ui.home

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** The new chat screen and its pickers (HOME). */
val HomeArea = Area("home") {
    screen<Route.ChatsRoot> { HomeScreen(areaViewModel { HomeViewModel(it.repository) }, navigator, root = true) }
    screen<Route.Home> { HomeScreen(areaViewModel { g -> HomeViewModel(g.repository).also { vm -> it.projectId?.let(vm::onProject) } }, navigator, projectId = it.projectId) }
    // A draft in a project is the new chat screen with this project, until the thread area has its own.
    screen<Route.Draft> { HomeScreen(areaViewModel { g -> HomeViewModel(g.repository).also { vm -> it.projectId?.let(vm::onProject) } }, navigator, projectId = it.projectId) }
    screen<Route.EnvironmentPicker> { Placeholder(stringResource(R.string.title_environment), it) }
    screen<Route.Repositories> { Placeholder(stringResource(R.string.title_repositories), it) }
    screen<Route.BranchPicker> { Placeholder(stringResource(R.string.title_branch), it) }
}
