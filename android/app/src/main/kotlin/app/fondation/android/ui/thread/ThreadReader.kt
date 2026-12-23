package app.fondation.android.ui.thread

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.data.FondationRepository
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.message.markdown.MarkdownText
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.TimelineItemView
import uniffi.fondation_client_core.TimelineKind

/** A thread to read beside another one: its messages, and one line for each other row. */
@Composable
fun ThreadReader(repo: FondationRepository, threadId: String, modifier: Modifier = Modifier, fullScreen: Boolean = false, onBack: (() -> Unit)? = null, onToggle: () -> Unit) {
    val c = Fondation.colors
    val items by remember(repo, threadId) { repo.timeline(threadId) }.collectAsStateWithLifecycle()
    val shell by repo.shell.collectAsStateWithLifecycle()
    var attempt by remember(threadId) { mutableIntStateOf(0) }
    var loaded by remember(threadId) { mutableStateOf<Boolean?>(null) }
    LaunchedEffect(threadId, attempt) { loaded = null; loaded = repo.openThread(threadId).isSuccess }
    val thread = shell?.activeThreads?.firstOrNull { it.id == threadId }
    val project = shell?.projects?.firstOrNull { it.id == thread?.projectId }?.name
    Column(modifier.fillMaxSize().background(c.screen).safeDrawingPadding()) {
        Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(horizontal = 12.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
            onBack?.let { RoundBarButton(Sym.Back, stringResource(R.string.back), it, size = 15) }
            Column(Modifier.weight(1f)) {
                Text(
                    thread?.title?.ifBlank { null } ?: stringResource(R.string.thread), Modifier.semantics { heading() },
                    style = Type.scaled(16, FontWeight.Bold), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis,
                )
                val line = listOfNotNull(project, shell?.environmentName?.ifBlank { null }).joinToString(" · ")
                if (line.isNotEmpty()) Text(line, style = Type.scaled(12), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            RoundBarButton(
                if (fullScreen) Sym.Close else Sym.Maximize, stringResource(if (fullScreen) R.string.close_thread else R.string.maximize_thread), onToggle, size = 15,
            )
        }
        when {
            items.isNotEmpty() -> LazyColumn(Modifier.weight(1f), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                items(items, key = { it.id }) { ReaderRow(it) }
            }
            loaded == null -> Box(Modifier.fillMaxSize(), Alignment.Center) { Spinner() }
            loaded == true -> Box(Modifier.fillMaxSize(), Alignment.Center) { Text(stringResource(R.string.reader_empty), style = Type.scaled(15), color = c.muted) }
            else -> Column(Modifier.fillMaxSize(), Arrangement.Center, Alignment.CenterHorizontally) {
                Text(stringResource(R.string.reader_failed), style = Type.scaled(15), color = c.muted)
                LinkButton(stringResource(R.string.try_again), { attempt++ }, size = 14)
            }
        }
    }
}

@Composable
private fun ReaderRow(item: TimelineItemView) {
    val c = Fondation.colors
    when (item.kind) {
        TimelineKind.User -> Box(Modifier.fillMaxWidth().padding(start = 40.dp), Alignment.CenterEnd) {
            Text(item.text, Modifier.background(c.chip, RoundedCornerShape(16.dp)).padding(horizontal = 12.dp, vertical = 8.dp), style = Type.scaled(15), color = c.fg)
        }
        TimelineKind.Assistant -> MarkdownText(item.text)
        else -> Text(item.text, style = Type.scaled(12, design = FontDesign.Monospaced), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}
