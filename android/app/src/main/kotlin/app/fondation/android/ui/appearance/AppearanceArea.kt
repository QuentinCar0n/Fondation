package app.fondation.android.ui.appearance

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** Settings of the looks and of the rows (SETA). */
val AppearanceArea = Area("appearance") {
    screen<Route.ThreadRowLayout> { Placeholder(stringResource(R.string.title_layout), it) }
    screen<Route.ThreadRowShowAs> { Placeholder(stringResource(R.string.title_show_as), it) }
    screen<Route.Project> { Placeholder(stringResource(R.string.title_project), it) }
    settingsPage(SettingsPageSpec("Appearance", R.string.title_appearance, Sym.Appearance) { Placeholder(stringResource(R.string.title_appearance)) })
    settingsPage(SettingsPageSpec("Thread rows", R.string.title_thread_rows, Sym.AlignLeft, advanced = true) { Placeholder(stringResource(R.string.title_thread_rows)) })
    settingsPage(SettingsPageSpec("Labs", R.string.title_labs, Sym.Labs, advanced = true) { Placeholder(stringResource(R.string.title_labs)) })
}
