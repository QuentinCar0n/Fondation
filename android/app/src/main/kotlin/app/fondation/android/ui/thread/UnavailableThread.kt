package app.fondation.android.ui.thread

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.UiError
import app.fondation.android.data.uiError
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.launch

/** Why a thread cannot show. The environments area gives the first and the third, with several machines. */
sealed interface Unavailable {
    data object UnknownEnvironment : Unavailable
    data class Unsupported(val machine: String) : Unavailable
    data class Paused(val machine: String, val resume: () -> Unit) : Unavailable
    data class NotFound(val machine: String, val reconnect: suspend () -> Unit) : Unavailable
}

/** The machine does not know this thread: ask again, or look at the computers. */
@Composable
fun ThreadNotFoundScreen(graph: AppGraph, threadId: String, navigator: Navigator, onBack: (() -> Unit)?) {
    val shell by graph.repository.shell.collectAsStateWithLifecycle()
    val machine = shell?.environmentName?.ifBlank { null } ?: stringResource(R.string.this_device)
    UnavailableThread(
        Unavailable.NotFound(machine) {
            graph.repository.call { refreshShell() }
            // Still unknown: the page stays. Any other answer opens the thread, which tells what fails.
            val error = graph.repository.openThread(threadId).exceptionOrNull()?.uiError
            if (!(error is UiError.Server && error.code == 404)) navigator.shell.openThread(threadId)
        },
        onBack, { navigator.open(Route.Environments) },
    )
}

@Composable
fun UnavailableThread(reason: Unavailable, onBack: (() -> Unit)?, onComputers: () -> Unit) {
    val c = Fondation.colors
    val scope = rememberCoroutineScope()
    var busy by remember(reason::class) { mutableStateOf(false) }
    val (title, detail, machine) = when (reason) {
        Unavailable.UnknownEnvironment -> Triple(stringResource(R.string.environment_not_added), stringResource(R.string.environment_not_added_detail), null)
        is Unavailable.Unsupported -> Triple(stringResource(R.string.client_not_supported), stringResource(R.string.client_not_supported_detail), reason.machine)
        is Unavailable.Paused -> Triple(stringResource(R.string.environment_paused, reason.machine), stringResource(R.string.environment_paused_detail), reason.machine)
        is Unavailable.NotFound -> Triple(stringResource(R.string.thread_not_found), stringResource(R.string.thread_not_found_detail, reason.machine), reason.machine)
    }
    FondationPage(
        onBack = onBack,
        title = {
            Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) { heading() }, horizontalAlignment = Alignment.CenterHorizontally) {
                Text(stringResource(R.string.thread), style = Type.scaled(17, FontWeight.SemiBold), color = c.fg)
                machine?.let { Text(it, style = Type.scaled(12), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis) }
            }
        },
    ) { padding ->
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(padding).heightIn(min = 560.dp), Arrangement.Center, Alignment.CenterHorizontally) {
            Column(Modifier.width(256.dp).padding(bottom = 96.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                Text(title, style = Type.scaled(20, FontWeight.Bold), color = c.fg, textAlign = TextAlign.Center)
                Text(detail, Modifier.padding(top = 6.dp), style = Type.scaled(17), color = c.muted, textAlign = TextAlign.Center)
                Row(Modifier.padding(top = 24.dp), Arrangement.spacedBy(8.dp)) {
                    when (reason) {
                        Unavailable.UnknownEnvironment -> Pill(stringResource(R.string.add_computer), true, onClick = onComputers)
                        is Unavailable.Unsupported -> Pill(stringResource(R.string.title_computers), true, onClick = onComputers)
                        is Unavailable.Paused -> {
                            Pill(stringResource(R.string.resume), true, onClick = reason.resume)
                            Pill(stringResource(R.string.title_computers), false, onClick = onComputers)
                        }
                        is Unavailable.NotFound -> {
                            Pill(stringResource(R.string.reconnect), true, busy) { busy = true; scope.launch { reason.reconnect(); busy = false } }
                            Pill(stringResource(R.string.title_computers), false, onClick = onComputers)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun androidx.compose.foundation.layout.RowScope.Pill(text: String, primary: Boolean, busy: Boolean = false, onClick: () -> Unit) {
    val c = Fondation.colors
    val ink = if (primary) c.inverseFg else c.fg
    Row(
        Modifier.weight(1f).heightIn(min = 44.dp).alpha(if (busy) 0.55f else 1f).pressable(onClick, enabled = !busy)
            .then(if (primary) Modifier.background(c.fg, CircleShape) else Modifier.border(1.dp, c.fg.copy(alpha = 0.15f), CircleShape)).padding(horizontal = 12.dp),
        Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally), Alignment.CenterVertically,
    ) {
        if (busy) Spinner(size = 12, color = ink)
        Box(Modifier.padding(vertical = 8.dp)) { Text(text, style = Type.scaled(13, FontWeight.Bold), color = ink, maxLines = 1, overflow = TextOverflow.Ellipsis) }
    }
}
