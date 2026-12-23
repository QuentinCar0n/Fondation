package app.fondation.android.ui.browser

import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.PanelPlaceholder
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.Route

/** Browser, local previews and devices (BROW). */
val BrowserArea = Area("browser") {
    screen<Route.Browser> { Placeholder(stringResource(R.string.title_browser), it) }
    screen<Route.LocalPreview> { Placeholder(stringResource(R.string.title_preview), it) }
    screen<Route.Device> { Placeholder(stringResource(R.string.title_device), it) }
    panel(PanelSurface.Preview) { PanelPlaceholder(PanelSurface.Preview) }
    panel(PanelSurface.Devices) { PanelPlaceholder(PanelSurface.Devices) }
}
