package app.fondation.android.ui.notifications

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.registry.SettingsGroup
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym

/** The bell, the banners, their settings (NOTIF). */
val NotificationsArea = Area("notifications") {
    screen<Route.NotificationInbox> { Placeholder(stringResource(R.string.title_notifications), it) }
    screen<Route.NotificationHistory> { Placeholder(stringResource(R.string.title_notification_history), it) }
    settingsPage(SettingsPageSpec("Notifications", R.string.title_notifications, Sym.Notifications, SettingsGroup.App, 10) { Placeholder(stringResource(R.string.title_notifications)) })
}
