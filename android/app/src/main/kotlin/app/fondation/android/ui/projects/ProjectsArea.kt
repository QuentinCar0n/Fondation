package app.fondation.android.ui.projects

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Adding a project and moving a thread to one (PROJ). */
val ProjectsArea = Area("projects") {
    screen<Route.AddProject> { Placeholder(stringResource(R.string.title_add_project), it) }
    screen<Route.AddProjectMove> { Placeholder(stringResource(R.string.title_add_project), it) }
    screen<Route.NewProject> { Placeholder(stringResource(R.string.title_new_project), it) }
    screen<Route.LocalFolder> { Placeholder(stringResource(R.string.title_local_folder), it) }
    screen<Route.CloneRepository> { Placeholder(stringResource(R.string.title_clone_repository), it) }
    screen<Route.CloneDestination> { Placeholder(stringResource(R.string.title_clone_destination), it) }
    screen<Route.WorkspaceFolder> { Placeholder(stringResource(R.string.title_workspace_folder), it) }
}
