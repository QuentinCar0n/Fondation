package app.fondation.android.ui.thread

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.components.ErrorBanner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.registry.AreaBuilder
import app.fondation.android.ui.registry.ThreadSlot
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.status.ArchivedBar
import app.fondation.android.ui.thread.status.StatusStrip
import app.fondation.android.ui.thread.status.StopPill
import app.fondation.android.ui.thread.status.WorktreeSetupCard
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.ConnectionState

/** What the thread area itself puts in the slots of the screen. */
internal fun AreaBuilder.threadSlots() {
    threadSlot(ThreadSlot.TimelineTop, "worktree-setup", order = 500) { WorktreeRow() }
    threadSlot(ThreadSlot.AboveComposer, "status", order = 300) { StatusStack() }
    threadSlot(ThreadSlot.AboveComposer, "error", order = 1300) { ErrorRow() }
    threadSlot(ThreadSlot.ComposerTop, "quote", order = 100) { QuoteChip() }
    threadSlot(ThreadSlot.ComposerTop, "restored-files", order = 200) { RestoredFiles() }
    composerBar("archived", 400, { it.state.archived }) { ArchivedBar(commands::unarchive) }
    // The question is answered in its card. The draft waits.
    composerBar("question", 500, { it.feed.state.value.status?.answerItemId != null }) {}
}

@Composable
private fun ThreadScope.WorktreeRow() {
    val feed by feed.state.collectAsStateWithLifecycle()
    feed.worktree?.let { WorktreeSetupCard(it, { commands.cancelSetup() }, { commands.workLocally() }) }
}

/** The stop pill first; without it, the state of the thread. */
@Composable
private fun ThreadScope.StatusStack() {
    val stop by stopWatch.state.collectAsStateWithLifecycle()
    val feedState by feed.state.collectAsStateWithLifecycle()
    val connection by graph.repository.connection.collectAsStateWithLifecycle()
    val away = awayFromEnd
    // The model tells what the page already says; it is asked off the main thread, for it may be busy.
    val status by produceState(feedState.status, feedState.status, away) { value = withContext(Dispatchers.Default) { feed.status(!catalog.canOperate, away) } }
    val stopping = stop.pending && (state.running || stop.alive)
    // Offline, the connection line says "last seen working".
    val hidden = stopping || (connection != ConnectionState.ONLINE && state.running) || !feedState.ready
    StopPill(stop, state.running) { stopWatch.force() }
    StatusStrip(status?.strip.takeUnless { hidden }, status?.line, ::scrollToEnd)
}

@Composable
private fun ThreadScope.ErrorRow() {
    val connection by graph.repository.connection.collectAsStateWithLifecycle()
    val error = state.error ?: return
    if (connection == ConnectionState.ONLINE) ErrorBanner(threadErrorText(error), ::dismissError, Modifier.padding(horizontal = 12.dp), onRetry = { dismissError(); reload() })
}

/** The passage the next message answers. */
@Composable
private fun ThreadScope.QuoteChip() {
    val quote = state.quote ?: return
    val c = Fondation.colors.panel
    val group = stringResource(R.string.replying_to_response)
    val open = stringResource(R.string.open_quote)
    Row(
        Modifier.testTag("fd.composer.quote").fillMaxWidth().padding(start = 6.dp, end = 6.dp, top = 6.dp).semantics { contentDescription = group }.background(c.pill, Shapes.inner).padding(start = 10.dp),
        Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
    ) {
        Symbol(Sym.Reply, 11, tint = c.fgMuted)
        Box(Modifier.weight(1f).heightIn(min = 36.dp).pressable(::openQuoteSheet).semantics { contentDescription = open }, Alignment.CenterStart) {
            Text(quote.text.replace('\n', ' '), style = Type.scaled(12), color = c.fgMuted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        SymbolButton(Sym.Close, stringResource(R.string.cancel_reply), { setQuote(null) }, size = 12, box = 36, tint = c.fgMuted)
    }
}

/** Files that came back with "Edit from here". The attachments area replaces them with its own chips. */
@Composable
private fun ThreadScope.RestoredFiles() {
    if (state.attachments.isEmpty()) return
    val c = Fondation.colors.panel
    Row(Modifier.horizontalScroll(rememberScrollState()).padding(start = 6.dp, end = 6.dp, top = 6.dp), Arrangement.spacedBy(6.dp)) {
        state.attachments.forEach { file ->
            Row(Modifier.background(c.pill, Shapes.inner).padding(start = 10.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
                Symbol(Sym.Attach, 12, tint = c.fgMuted)
                Text(file.filename, Modifier.widthIn(max = 180.dp), style = Type.scaled(12), color = c.fg, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                SymbolButton(Sym.Close, stringResource(R.string.remove_named, file.filename), { removeAttachment(file) }, size = 12, box = 36, tint = c.fgMuted)
            }
        }
    }
}
