package app.fondation.android.ui.health

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Health (HEALTH). */
val HealthArea = Area("health") {
    screen<Route.Health> { Placeholder(stringResource(R.string.title_health), it) }
    screen<Route.HealthOptIn> { Placeholder(stringResource(R.string.title_health), it) }
    screen<Route.HealthMetric> { Placeholder(stringResource(R.string.title_health), it) }
}
