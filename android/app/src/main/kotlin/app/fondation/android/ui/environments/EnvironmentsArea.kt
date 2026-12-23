package app.fondation.android.ui.environments

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Computers: list, adding one, detail (ENV). */
val EnvironmentsArea = Area("environments") {
    screen<Route.AddComputer> { Placeholder(stringResource(R.string.title_add_computer), it) }
    screen<Route.Environment> { Placeholder(stringResource(R.string.title_computer), it) }
}
