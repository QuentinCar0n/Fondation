package app.fondation.android.ui.relations

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.PanelPlaceholder
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** What surrounds a thread: agents, queue, goal, handoff, guests (REL). */
val RelationsArea = Area("relations") {
    screen<Route.BackgroundWork> { Placeholder(stringResource(R.string.title_background_work), it) }
    screen<Route.ThreadAgents> { Placeholder(stringResource(R.string.title_agents), it) }
    screen<Route.SubagentWork> { Placeholder(stringResource(R.string.title_agent), it) }
    screen<Route.QueuedMessages> { Placeholder(stringResource(R.string.title_queued), it) }
    screen<Route.Handoff> { Placeholder(stringResource(R.string.title_continue_on_another_machine), it) }
    screen<Route.LinkedThread> { Placeholder(stringResource(R.string.title_linked_thread), it) }
    screen<Route.Goal> { Placeholder(stringResource(R.string.title_goal), it) }
    screen<Route.GuestShare> { Placeholder(stringResource(R.string.title_share_with_guest), it) }
    screen<Route.ThreadWorkspace> { Placeholder(stringResource(R.string.title_workspace), it) }
    panel(PanelSurface.SideChat) { PanelPlaceholder(PanelSurface.SideChat) }
}
