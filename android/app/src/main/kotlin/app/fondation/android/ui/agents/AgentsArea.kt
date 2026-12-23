package app.fondation.android.ui.agents

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsGroup
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** AI accounts, extensions, memory, connectors, source control (SETB). */
val AgentsArea = Area("agents") {
    screen<Route.ProviderAccount> { Placeholder(stringResource(R.string.title_account), it) }
    settingsPage(SettingsPageSpec("Agents", R.string.title_ai_accounts, Sym.Sparkles, SettingsGroup.Account, 20) { Placeholder(stringResource(R.string.title_ai_accounts)) })
    settingsPage(SettingsPageSpec("Providers", R.string.title_ai_providers, Sym.Sparkles) { Placeholder(stringResource(R.string.title_ai_providers)) })
    settingsPage(SettingsPageSpec("Extensions", R.string.title_extensions, Sym.Widgets, SettingsGroup.App, 40) { Placeholder(stringResource(R.string.title_extensions)) })
    settingsPage(SettingsPageSpec("Memory", R.string.title_memory, Sym.Brain) { Placeholder(stringResource(R.string.title_memory)) })
    settingsPage(SettingsPageSpec("Connectors", R.string.title_connectors, Sym.Link) { Placeholder(stringResource(R.string.title_connectors)) })
    settingsPage(SettingsPageSpec("Source control & issues", R.string.title_source_control_issues, Sym.Branch, advanced = true) { Placeholder(stringResource(R.string.title_source_control_issues)) })
}
