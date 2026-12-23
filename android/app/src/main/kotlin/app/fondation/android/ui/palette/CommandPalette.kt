package app.fondation.android.ui.palette

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.components.MonogramTile
import app.fondation.android.ui.components.PlainTextField
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.searchExcerpt

private val DigitKeys = listOf(Key.One, Key.Two, Key.Three, Key.Four, Key.Five, Key.Six, Key.Seven, Key.Eight, Key.Nine)

/** Ctrl+K, from anywhere in the app. */
fun isPaletteShortcut(e: KeyEvent): Boolean = e.type == KeyEventType.KeyDown && e.isCtrlPressed && e.key == Key.K

/**
 * Card in the center of the window over a dimmed app. Arrows, Enter, Escape and Ctrl+1 to Ctrl+9
 * work from the text field. A chosen row closes the card, then runs 0.25 s later.
 */
@Composable
fun CommandPalette(visible: Boolean, viewModel: () -> PaletteViewModel, onAction: (PaletteAction) -> Unit, onClose: () -> Unit) {
    val motion = LocalMotion.current
    val scope = rememberCoroutineScope()
    AnimatedVisibility(visible, enter = fadeIn(motion.snappy()), exit = fadeOut(motion.snappy())) {
        val vm = remember { viewModel() }
        PaletteCard(vm, onClose) { item ->
            onClose()
            if (item.action == PaletteAction.GroupByProject) vm.toggleGrouping()
            else scope.launch { delay(250); onAction(item.action) }
        }
    }
}

@Composable
private fun PaletteCard(vm: PaletteViewModel, onClose: () -> Unit, run: (PaletteItem) -> Unit) {
    val c = Fondation.colors
    val state by vm.state.collectAsStateWithLifecycle()
    val focus = remember { FocusRequester() }
    val list = rememberLazyListState()
    val title = stringResource(R.string.command_palette)
    val closeLabel = stringResource(R.string.close_command_palette)
    BackHandler(onBack = onClose)
    LaunchedEffect(Unit) { focus.requestFocus() }
    LaunchedEffect(state.selected) {
        if (state.results.isEmpty()) return@LaunchedEffect
        val height = list.layoutInfo.viewportSize.height
        list.animateScrollToItem(state.selected, -height / 2)
    }
    Box(
        Modifier.fillMaxSize().onPreviewKeyEvent { e ->
            if (e.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
            val digit = DigitKeys.indexOf(e.key)
            when {
                e.key == Key.DirectionDown -> vm.move(1)
                e.key == Key.DirectionUp -> vm.move(-1)
                e.key == Key.Escape || isPaletteShortcut(e) -> onClose()
                e.key == Key.Enter -> state.results.getOrNull(state.selected)?.let(run)
                e.isCtrlPressed && digit >= 0 -> state.results.getOrNull(digit)?.let(run)
                else -> return@onPreviewKeyEvent false
            }
            true
        },
    ) {
        Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.45f)).semantics { contentDescription = closeLabel }.clickable(null, null, role = Role.Button, onClick = onClose))
        BoxWithConstraints(Modifier.fillMaxSize().safeDrawingPadding().padding(vertical = 16.dp), Alignment.Center) {
            val width = minOf(600.dp, maxWidth - 32.dp)
            val height = minOf(520.dp, maxHeight - 48.dp)
            Column(
                Modifier.size(width, height).clip(Shapes.palette).background(c.popover.copy(alpha = 0.98f)).border(1.dp, c.border, Shapes.palette)
                    .semantics { paneTitle = title },
            ) {
                Row(
                    Modifier.fillMaxWidth().padding(start = 23.dp, end = 22.dp, top = 14.dp, bottom = 10.dp).heightIn(min = 38.dp),
                    Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
                ) {
                    Symbol(Sym.Search, 15, tint = c.muted)
                    PlainTextField(
                        state.query, vm::onQuery, stringResource(R.string.palette_placeholder), Modifier.weight(1f).focusRequester(focus),
                        action = ImeAction.Go, onAction = { state.results.getOrNull(state.selected)?.let(run) }, label = stringResource(R.string.palette_label),
                    )
                }
                LazyColumn(Modifier.weight(1f), list, contentPadding = androidx.compose.foundation.layout.PaddingValues(bottom = 8.dp)) {
                    if (state.results.isEmpty()) item {
                        val text = if (state.searching) R.string.searching else if (state.searchFailed) R.string.search_messages_failed else R.string.no_results
                        Text(stringResource(text), Modifier.fillMaxWidth().padding(20.dp), style = Type.scaled(16), color = c.muted, textAlign = TextAlign.Center)
                    }
                    items(state.results.size, key = { state.results[it].id }) { i ->
                        val item = state.results[i]
                        if (item.snippet != null && state.results.getOrNull(i - 1)?.snippet == null) {
                            Text(stringResource(R.string.in_messages), Modifier.padding(start = 20.dp, top = 16.dp, bottom = 4.dp), style = Type.scaled(12), color = c.muted)
                        }
                        PaletteRow(item, i, i == state.selected, state.query) { run(item) }
                    }
                    if (state.results.isNotEmpty() && state.searching) item {
                        Text(stringResource(R.string.searching_messages), Modifier.padding(start = 20.dp, top = 8.dp), style = Type.scaled(12), color = c.muted)
                    }
                }
            }
        }
    }
}

@Composable
private fun PaletteRow(item: PaletteItem, index: Int, selected: Boolean, query: String, onClick: () -> Unit) {
    val c = Fondation.colors
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 8.dp).clip(RoundedCornerShape(12.dp))
            .background(if (selected) c.overlay.copy(alpha = 0.08f) else Color.Transparent)
            .clickable(role = Role.Button, onClick = onClick).semantics { this.selected = selected }
            .heightIn(min = 44.dp).padding(horizontal = 12.dp, vertical = 4.dp),
        Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.width(40.dp), Alignment.Center) {
                    item.monogram?.let { MonogramTile(it) } ?: item.symbol?.let { Symbol(it, 17, tint = if (selected) c.fg else c.muted) }
                }
                Text(item.title, Modifier.weight(1f, fill = false).alignByBaseline(), style = Type.scaled(16), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (item.kind != PaletteKind.Command) item.detail?.let {
                    Text(it, Modifier.alignByBaseline().padding(start = 8.dp), style = Type.scaled(14), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
            if (item.snippet != null) Excerpt(item.snippet, item.source, query, Modifier.padding(start = 40.dp))
            else if (item.kind == PaletteKind.Command) item.detail?.let {
                Text(it, Modifier.padding(start = 40.dp), style = Type.scaled(13), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        if (index < 9) Text(stringResource(R.string.palette_shortcut, index + 1), style = Type.scaled(14).tabular(), color = c.muted)
    }
}

/** Words of a message around a search, the found ones in bold, after the author ("You:", "Agent:"). */
@Composable
fun Excerpt(snippet: String, source: String?, query: String, modifier: Modifier = Modifier, size: Number = 13) {
    val c = Fondation.colors
    val excerpt = remember(snippet, source, query) { searchExcerpt(snippet, source, query) }
    val prefix = excerpt.prefix?.let { "$it " }.orEmpty()
    val spans = buildList {
        if (prefix.isNotEmpty()) add(AnnotatedString.Range(SpanStyle(if (excerpt.fromUser) c.muted else c.emerald), 0, prefix.length))
        excerpt.highlights.forEach {
            add(AnnotatedString.Range(SpanStyle(c.fg, fontWeight = FontWeight.Bold), prefix.length + it.start.toInt(), prefix.length + it.end.toInt()))
        }
    }
    Text(AnnotatedString(prefix + excerpt.text, spans), modifier, style = Type.scaled(size), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
}
