package app.fondation.android.ui.files

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.PanelPlaceholder
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Files of a thread (FILES). */
val FilesArea = Area("files") {
    screen<Route.File> { Placeholder(stringResource(R.string.title_file), it) }
    panel(PanelSurface.Files) { PanelPlaceholder(PanelSurface.Files) }
}
