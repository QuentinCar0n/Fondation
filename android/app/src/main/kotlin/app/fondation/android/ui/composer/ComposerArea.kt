package app.fondation.android.ui.composer

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** The message box beyond its text: menus, model, permissions, drafts (COMP). */
val ComposerArea = Area("composer") {
    screen<Route.ThreadSettings> { Placeholder(stringResource(R.string.title_thread_settings), it) }
}
