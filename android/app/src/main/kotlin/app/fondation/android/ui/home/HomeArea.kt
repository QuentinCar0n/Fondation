package app.fondation.android.ui.home

import androidx.compose.runtime.Composable
import app.fondation.android.AppGraph
import app.fondation.android.data.LocalSettings
import app.fondation.android.data.SettingsStore
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.composer.DraftKey
import app.fondation.android.ui.composer.modelPlan
import app.fondation.android.ui.composer.modelPrefs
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
    LocalSettings.current.let { settings ->
        HomeScreen(areaViewModel { g -> HomeViewModel(g.repository, g.daemon, g.newChat, g.tasks, g.chatWriting(settings)).also { vm -> projectId?.let(vm::onProject) } }, graph, navigator, root = root, projectId = projectId)
    }

/** The composer of a new chat takes its drafts, its models and its outbox from the app. */
private fun AppGraph.chatWriting(settings: SettingsStore) = ChatWriting(
    draft = { drafts.of(DraftKey(null, it)) },
    plan = { project, picked -> modelPlan(machineCatalog.choices.value, settings.modelPrefs(), null, null, picked, project?.defaultProviderInstanceId) },
    deliver = { turn -> launch { deliver(turn) } },
)
