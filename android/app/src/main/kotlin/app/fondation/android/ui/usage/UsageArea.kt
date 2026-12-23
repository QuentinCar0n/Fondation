package app.fondation.android.ui.usage

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsGroup
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** Usage and limits (USE). */
val UsageArea = Area("usage") {
    screen<Route.Usage> { Placeholder(stringResource(R.string.title_usage), it) }
    screen<Route.UsageLimits> { Placeholder(stringResource(R.string.title_usage), it) }
    screen<Route.UsageAccount> { Placeholder(stringResource(R.string.title_account), it) }
    settingsPage(SettingsPageSpec("Usage & limits", R.string.title_usage_limits, Sym.UsageDetail, SettingsGroup.Account, 30) { Placeholder(stringResource(R.string.title_usage_limits)) })
}
