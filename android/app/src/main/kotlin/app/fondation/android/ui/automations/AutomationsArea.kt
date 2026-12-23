package app.fondation.android.ui.automations

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** Automations and scheduled tasks (AUTO). */
val AutomationsArea = Area("automations") {
    screen<Route.Automations> { Placeholder(stringResource(R.string.title_automations), it) }
    screen<Route.Automation> { Placeholder(stringResource(R.string.title_automation), it) }
    screen<Route.AutomationTemplates> { Placeholder(stringResource(R.string.title_templates), it) }
    screen<Route.TaskEditor> { Placeholder(stringResource(R.string.title_scheduled_task), it) }
    screen<Route.TaskThreadPicker> { Placeholder(stringResource(R.string.title_choose_a_thread), it) }
    screen<Route.TaskBranchPicker> { Placeholder(stringResource(R.string.title_base_branch), it) }
    screen<Route.WebhookDeliveries> { Placeholder(stringResource(R.string.title_webhook_deliveries), it) }
    settingsPage(SettingsPageSpec("Scheduled tasks", R.string.title_scheduled_tasks, Sym.Clock, advanced = true) { Placeholder(stringResource(R.string.title_scheduled_tasks)) })
}
