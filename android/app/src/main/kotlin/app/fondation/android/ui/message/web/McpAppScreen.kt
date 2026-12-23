package app.fondation.android.ui.message.web

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.registry.ScreenScope
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.feed.defaultTimelineOptions
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.SendOptions
import uniffi.fondation_client_core.TimelineCard
import uniffi.fondation_client_core.TimelineFolds
import uniffi.fondation_client_core.TimelineModel
import uniffi.fondation_client_core.TimelineRowContent

private sealed interface Found {
    data object Looking : Found
    data object Nothing : Found
    class App(val card: TimelineCard.McpApp) : Found
}

/** The app of a tool, over the whole screen. It is read from the item of the thread, never from the link. */
@Composable
fun ScreenScope.McpAppScreen(route: Route.McpApp) {
    val c = Fondation.colors
    val scope = rememberCoroutineScope()
    val found by produceState<Found>(Found.Looking, route) {
        val complete = route.environmentId.isNotEmpty() && route.threadId.isNotEmpty() && route.itemId.isNotEmpty()
        value = (if (complete) graph.repository.openThread(route.threadId) else null)?.let {
            graph.repository.call {
                TimelineModel(defaultTimelineOptions(), TimelineFolds()).let { m ->
                    feedTimeline(route.threadId, m)
                    m.update().rows.firstNotNullOfOrNull { row -> (row.content as? TimelineRowContent.Item)?.entry?.takeIf { it.itemId == route.itemId }?.card as? TimelineCard.McpApp }
                }
            }.getOrNull()
        }?.let(Found::App) ?: Found.Nothing
    }
    Column(Modifier.fillMaxSize().background(c.screen).safeDrawingPadding()) {
        val app = (found as? Found.App)?.card
        Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).padding(start = 16.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(app?.server ?: stringResource(R.string.mcp_app_word), Modifier.weight(1f).semantics { heading() }, style = Type.scaled(17, FontWeight.SemiBold), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
            SymbolButton(Sym.Close, stringResource(R.string.exit_full_screen), navigator::back, size = 15, box = 44, tint = c.fg)
        }
        when {
            found is Found.Looking -> Box(Modifier.fillMaxSize(), Alignment.Center) { Spinner() }
            app == null -> Text(stringResource(R.string.mcp_app_not_shown), Modifier.padding(24.dp), style = Type.scaled(14), color = c.muted)
            else -> McpAppFrame(app.server, app.html, Modifier.weight(1f), fill = true) { text -> scope.launch { graph.repository.call { sendMessage(route.threadId, text, SendOptions()) } } }
        }
    }
}
