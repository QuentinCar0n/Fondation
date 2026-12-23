package app.fondation.android.ui.workflows

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** Workflow runs (WF). */
val WorkflowsArea = Area("workflows") {
    screen<Route.Workflows> { Placeholder(stringResource(R.string.title_workflows), it) }
    screen<Route.Workflow> { Placeholder(stringResource(R.string.title_workflow_run), it) }
    screen<Route.WorkflowStep> { Placeholder(stringResource(R.string.title_step), it) }
    settingsPage(SettingsPageSpec("Workflows", R.string.title_workflows, Sym.Workflow, advanced = true) { Placeholder(stringResource(R.string.title_workflows)) })
}
