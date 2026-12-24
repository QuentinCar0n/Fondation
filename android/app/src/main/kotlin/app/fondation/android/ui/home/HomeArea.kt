package app.fondation.android.ui.home

import androidx.compose.runtime.Composable
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.ScreenScope
import app.fondation.android.ui.shell.Route

/** The new chat screen and its pickers (HOME). */
val HomeArea = Area("home") {
    screen<Route.ChatsRoot> { NewChat(null, root = true) }
    screen<Route.Home> { NewChat(it.projectId) }
    // A draft in a project is the new chat screen with this project.
    screen<Route.Draft> { NewChat(it.projectId) }
    screen<Route.Repositories> { RepositoriesSheet(graph.newChat, navigator::back) }
    screen<Route.BranchPicker> { BranchSheet(graph.newChat, navigator::back) }
}

@Composable
private fun ScreenScope.NewChat(projectId: String?, root: Boolean = false) =
    HomeScreen(areaViewModel { g -> HomeViewModel(g.repository, g.daemon, g.newChat, g.tasks).also { vm -> projectId?.let(vm::onProject) } }, graph, navigator, root = root, projectId = projectId)
