package app.fondation.android.ui.remote

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Remote desktop (RDP). */
val RemoteDesktopArea = Area("remote") {
    screen<Route.RemoteDesktop> { Placeholder(stringResource(R.string.title_remote_desktop), it) }
}
