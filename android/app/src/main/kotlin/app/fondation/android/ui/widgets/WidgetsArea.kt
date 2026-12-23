package app.fondation.android.ui.widgets

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** Home screen widgets and their pages (WID), live updates of a turn (LIVE). */
val WidgetsArea = Area("widgets") {
    screen<Route.Widgets> { Placeholder(stringResource(R.string.title_widgets), it) }
    screen<Route.WidgetTemplate> { Placeholder(stringResource(R.string.title_template), it) }
    settingsPage(SettingsPageSpec("Widgets", R.string.title_widgets, Sym.Widgets) { Placeholder(stringResource(R.string.title_widgets)) })
}
