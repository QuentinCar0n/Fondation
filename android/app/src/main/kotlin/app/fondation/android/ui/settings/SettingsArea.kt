package app.fondation.android.ui.settings

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsGroup
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** The Settings home and the general pages (SETG). */
val SettingsArea = Area("settings") {
    screen<Route.Settings> { SettingsHome() }
    settingsPage(SettingsPageSpec("General", R.string.title_general, Sym.Settings, SettingsGroup.App, 20) { Placeholder(stringResource(R.string.title_general)) })
    settingsPage(SettingsPageSpec("Projects", R.string.title_chats_projects, Sym.Folder, SettingsGroup.App, 30) { Placeholder(stringResource(R.string.title_chats_projects)) })
    settingsPage(SettingsPageSpec("Advanced", R.string.title_advanced, Sym.FilterLines, SettingsGroup.More, 10) { Placeholder(stringResource(R.string.title_advanced)) })
    settingsPage(SettingsPageSpec("About", R.string.title_about, Sym.Info, SettingsGroup.More, 30) { Placeholder(stringResource(R.string.title_about)) })
    settingsPage(SettingsPageSpec("Chat", R.string.title_chat, Sym.SideChat) { Placeholder(stringResource(R.string.title_chat)) })
    settingsPage(SettingsPageSpec("Navigation tabs", R.string.title_navigation_tabs, Sym.Menu) { Placeholder(stringResource(R.string.title_navigation_tabs)) })
    settingsPage(SettingsPageSpec("Keyboard", R.string.title_keyboard, Sym.Keyboard) { Placeholder(stringResource(R.string.title_keyboard)) })
    settingsPage(SettingsPageSpec("Threads", R.string.title_chat_defaults, Sym.Browser, advanced = true) { Placeholder(stringResource(R.string.title_chat_defaults)) })
    settingsPage(SettingsPageSpec("Project settings", R.string.title_project_settings, Sym.Folder, advanced = true) { Placeholder(stringResource(R.string.title_project_settings)) })
    settingsPage(SettingsPageSpec("Worktrees", R.string.title_worktrees, Sym.Branch, advanced = true) { Placeholder(stringResource(R.string.title_worktrees)) })
    settingsPage(SettingsPageSpec("Maintenance", R.string.title_maintenance, Sym.Refresh, advanced = true) { Placeholder(stringResource(R.string.title_maintenance)) })
    settingsPage(SettingsPageSpec("Client Storage", R.string.title_client_storage, Sym.IconData, advanced = true) { Placeholder(stringResource(R.string.title_client_storage)) })
    settingsPage(SettingsPageSpec("Database Storage", R.string.title_database, Sym.IconData, advanced = true) { Placeholder(stringResource(R.string.title_database)) })
    settingsPage(SettingsPageSpec("Crash Reports", R.string.title_crash_reports, Sym.Triage, advanced = true) { Placeholder(stringResource(R.string.title_crash_reports)) })
    settingsPage(SettingsPageSpec("Legal", R.string.title_legal, Sym.FileText) { Placeholder(stringResource(R.string.title_legal)) })
    settingsPage(SettingsPageSpec("Open source licenses", R.string.title_open_source_licenses, Sym.FileText) { Placeholder(stringResource(R.string.title_open_source_licenses)) })
}
