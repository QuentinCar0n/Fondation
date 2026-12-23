package app.fondation.android.ui.terminal

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.PanelPlaceholder
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Terminals of a thread (TERM). */
val TerminalArea = Area("terminal") {
    screen<Route.Terminal> { Placeholder(stringResource(R.string.title_terminal), it) }
    screen<Route.TerminalOutput> { Placeholder(stringResource(R.string.title_terminal_output), it) }
    panel(PanelSurface.Terminal) { PanelPlaceholder(PanelSurface.Terminal) }
}
