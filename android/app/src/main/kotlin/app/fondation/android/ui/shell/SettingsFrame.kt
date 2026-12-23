package app.fondation.android.ui.shell

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.SearchField
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation

/**
 * Frame of the Settings home: the title, the close button of the phone's sheet, and the search
 * field, at the bottom on a phone and under the header on a tablet. The home itself is the screen
 * [Route.Settings]; it reads the query from [LocalPageSearch].
 */
@Composable
fun SettingsHomeFrame(navigator: Navigator, onClose: (() -> Unit)?) {
    var query by rememberSaveable { mutableStateOf("") }
    val tablet = onClose == null
    val placeholder = stringResource(R.string.search_settings)
    val page = Fondation.colors.screen
    FondationPage(
        leading = { onClose?.let { RoundBarButton(Sym.Close, stringResource(R.string.close), it, size = 15) } },
        title = {
            // Centered on the page: as much room at the right as the close button takes at the left.
            Box(Modifier.fillMaxWidth().padding(end = if (tablet) 0.dp else 52.dp), Alignment.Center) { PageTitle(stringResource(R.string.settings)) }
        },
        bottom = if (tablet) null else ({
            Box(Modifier.fillMaxWidth().background(Brush.verticalGradient(0f to page.copy(alpha = 0f), 0.12f to page)).padding(start = 20.dp, end = 20.dp, top = 8.dp, bottom = 8.dp)) {
                SearchField(query, { query = it }, placeholder, minHeight = 50)
            }
        }),
    ) { padding ->
        CompositionLocalProvider(LocalPageSearch provides PageSearch(query, padding)) {
            Box(Modifier.fillMaxSize()) {
                RouteContent(Route.Settings, navigator)
                if (tablet) Box(Modifier.padding(top = padding.calculateTopPadding(), start = 12.dp, end = 12.dp)) { SearchField(query, { query = it }, placeholder, minHeight = 44) }
            }
        }
    }
}

/** Title of a settings page, from its registered name. */
@Composable
fun SettingsPageFrame(title: String, navigator: Navigator, content: @Composable (androidx.compose.foundation.layout.PaddingValues) -> Unit) {
    FondationPage(title = { PageTitle(title) }, onBack = navigator::back) { content(it) }
}
