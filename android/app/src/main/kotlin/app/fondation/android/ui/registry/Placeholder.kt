package app.fondation.android.ui.registry

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.EmptyState
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.shell.Presentation
import app.fondation.android.ui.shell.Route

/** Stands in for a screen its area has not built yet. It says so, and Back works. */
@Composable
fun ScreenScope.Placeholder(name: String, route: Route? = null) {
    val sheet = route != null && route.presentation != Presentation.Push
    if (sheet) {
        // At the top: a medium sheet first shows its upper half.
        Box(Modifier.fillMaxSize(), Alignment.TopCenter) { EmptyState(name, Modifier.height(200.dp), message = stringResource(R.string.not_built_yet)) }
    } else {
        FondationPage(title = { PageTitle(name) }, onBack = { navigator.back() }) { padding ->
            Box(Modifier.fillMaxSize().padding(padding), Alignment.Center) { EmptyState(name, message = stringResource(R.string.not_built_yet)) }
        }
    }
}

/** Same, for a surface of the work panel. */
@Composable
fun PanelPlaceholder(surface: PanelSurface) = EmptyState(stringResource(surface.title), message = stringResource(R.string.not_built_yet))
