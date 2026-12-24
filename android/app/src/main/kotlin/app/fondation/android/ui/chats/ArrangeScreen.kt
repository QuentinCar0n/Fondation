package app.fondation.android.ui.chats

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListItemInfo
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import uniffi.fondation_client_core.ArrangeMove
import uniffi.fondation_client_core.ArrangeSection
import uniffi.fondation_client_core.ThreadView

/** A row of the list: a header (no thread), a thread, or the end of the settled ones. */
private data class ArrangeRow(val key: String, val section: ArrangeSection, val thread: ThreadView? = null)

private data class ArrangeDrag(val thread: ThreadView, val from: ArrangeSection, val y: Float, val at: String? = null, val after: Boolean = false, val move: ArrangeMove? = null)

private fun rowsOf(state: ArrangeState): List<ArrangeRow> = buildList {
    val s = state.sections ?: return@buildList
    fun section(which: ArrangeSection, list: List<ThreadView>) { add(ArrangeRow("h:$which", which)); list.forEach { add(ArrangeRow("t:${it.id}", which, it)) } }
    section(ArrangeSection.PINNED, s.pinned)
    section(ArrangeSection.ACTIVE, s.active)
    if (s.snoozed.isNotEmpty()) section(ArrangeSection.SNOOZED, if (state.snoozedOpen) s.snoozed else emptyList())
    section(ArrangeSection.SETTLED, if (state.settledOpen) s.settled.take(state.settledShown) else emptyList())
    if (state.settledOpen && (state.settledHidden > 0 || state.loading || state.loadFailed)) add(ArrangeRow("more", ArrangeSection.SETTLED))
}

/** "Arrange threads": the handle of a thread moves it in Pinned, or to another section. */
@Composable
fun ArrangeScreen(viewModel: ArrangeViewModel, onClose: () -> Unit) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val c = Fondation.colors
    val haptics = rememberHaptics()
    val list = rememberLazyListState()
    val rows = remember(state) { rowsOf(state) }
    val shown by rememberUpdatedState(rows)
    var drag by remember { mutableStateOf<ArrangeDrag?>(null) }

    fun follow(d: ArrangeDrag, y: Float): ArrangeDrag {
        val item = list.under(y) ?: return d.copy(y = y, at = null, move = null)
        val row = shown.firstOrNull { it.key == item.key } ?: return d.copy(y = y, at = null, move = null)
        val after = y > item.offset + item.size / 2f
        val pinned = shown.filter { it.section == ArrangeSection.PINNED && it.thread != null }.map { it.thread!!.id }
        val before = when {
            row.section != ArrangeSection.PINNED -> null
            row.thread == null -> pinned.firstOrNull { it != d.thread.id }
            after -> pinned.getOrNull(pinned.indexOf(row.thread.id) + 1)
            else -> row.thread.id
        }
        // In front of itself is where it is.
        val move = if (before == d.thread.id) null else viewModel.plan(d.thread.id, d.from, row.section, before)
        return d.copy(y = y, at = item.key as String, after = after || row.thread == null, move = move)
    }

    Column(Modifier.fillMaxSize().background(c.screen).safeDrawingPadding(), horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
            Text(stringResource(R.string.title_arrange_threads), Modifier.align(Alignment.Center).semantics { heading() }, style = Type.scaled(17, FontWeight.SemiBold), color = c.fg)
            SymbolButton(Sym.Close, stringResource(R.string.arrange_close), onClose, Modifier.align(Alignment.CenterEnd), size = 14, box = 44)
        }
        Text(stringResource(R.string.arrange_help), Modifier.padding(horizontal = 20.dp, vertical = 8.dp), style = Type.scaled(14), color = c.muted)
        Box(Modifier.weight(1f).widthIn(max = 720.dp).fillMaxWidth()) {
            LazyColumn(Modifier.fillMaxSize(), list, userScrollEnabled = drag == null) {
                items(rows.size, { rows[it].key }) { i ->
                    val row = rows[i]
                    val t = row.thread
                    Column {
                        val mark = drag?.takeIf { it.move != null && it.at == row.key }
                        if (mark != null && !mark.after) DropLine()
                        when {
                            t != null -> ThreadLine(t, row.section, viewModel, state.busy, dimmed = drag?.thread?.id == t.id, handle = Modifier.pointerInput(t.id, row.section, state.busy) {
                                if (state.busy) return@pointerInput
                                detectDragGestures(
                                    onDragStart = {
                                        val item = list.layoutInfo.visibleItemsInfo.firstOrNull { it.key == row.key } ?: return@detectDragGestures
                                        haptics.play(HapticLevel.Select)
                                        drag = ArrangeDrag(t, row.section, item.offset + item.size / 2f)
                                    },
                                    onDrag = { change, by ->
                                        change.consume()
                                        val was = drag ?: return@detectDragGestures
                                        val next = follow(was, was.y + by.y)
                                        if (next.move != was.move && next.move != null) haptics.play(HapticLevel.Select)
                                        drag = next
                                    },
                                    onDragEnd = { drag?.let { d -> d.move?.let { haptics.play(HapticLevel.Confirm); viewModel.apply(d.thread.id, it) } }; drag = null },
                                    onDragCancel = { drag = null },
                                )
                            })
                            row.key == "more" -> MoreSettled(state, viewModel::showMore)
                            else -> SectionLine(row.section, state, viewModel)
                        }
                        if (mark != null && mark.after) DropLine()
                    }
                }
            }
            drag?.let { d ->
                Column(
                    Modifier.offset { IntOffset(0, (d.y - 28.dp.toPx()).toInt()) }.padding(horizontal = 12.dp).fillMaxWidth().heightIn(min = 56.dp)
                        .background(c.popover, RoundedCornerShape(12.dp)).border(1.dp, c.border, RoundedCornerShape(12.dp)).padding(horizontal = 16.dp, vertical = 8.dp),
                    Arrangement.Center,
                ) {
                    Text(d.thread.title, style = Type.scaled(16), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    d.move?.let { Text(it.label, style = Type.scaled(12), color = c.muted) }
                }
            }
        }
    }
    if (state.refused) InfoAlert(stringResource(R.string.arrange_failed), stringResource(R.string.arrange_failed_detail), viewModel::refusalSeen)
}

private fun LazyListState.under(y: Float): LazyListItemInfo? {
    val items = layoutInfo.visibleItemsInfo
    return items.firstOrNull { y >= it.offset && y < it.offset + it.size } ?: if (items.isNotEmpty() && y < items.first().offset) items.first() else items.lastOrNull()
}

@Composable
private fun DropLine() = Box(Modifier.fillMaxWidth().padding(horizontal = 20.dp).height(2.dp).background(Fondation.colors.primary))

@Composable
private fun SectionLine(section: ArrangeSection, state: ArrangeState, viewModel: ArrangeViewModel) {
    val s = state.sections ?: return
    val c = Fondation.colors
    val (title, count) = when (section) {
        ArrangeSection.PINNED -> R.string.arrange_pinned to s.pinned.size
        ArrangeSection.ACTIVE -> R.string.arrange_active to s.active.size
        ArrangeSection.SNOOZED -> R.string.arrange_snoozed to s.snoozed.size
        ArrangeSection.SETTLED -> R.string.arrange_settled to s.settledCount.toInt()
    }
    val open = when (section) { ArrangeSection.SNOOZED -> state.snoozedOpen; ArrangeSection.SETTLED -> state.settledOpen; else -> null }
    val toggle = if (section == ArrangeSection.SNOOZED) viewModel::toggleSnoozed else viewModel::toggleSettled
    Row(
        Modifier.fillMaxWidth().then(if (open == null) Modifier else Modifier.clickable(onClick = toggle)).semantics(mergeDescendants = true) { heading() }.heightIn(min = 44.dp).padding(horizontal = 20.dp),
        Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
    ) {
        Text(stringResource(title, count), style = Type.scaled(15, FontWeight.SemiBold), color = c.muted)
        open?.let { Symbol(if (it) Sym.ExpandDown else Sym.Forward, 12, tint = c.tertiary) }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ThreadLine(t: ThreadView, section: ArrangeSection, viewModel: ArrangeViewModel, busy: Boolean, dimmed: Boolean, handle: Modifier) {
    val c = Fondation.colors
    val reorder = stringResource(R.string.arrange_reorder, t.title)
    val upText = stringResource(R.string.chats_move_up)
    val downText = stringResource(R.string.chats_move_down)
    Box(Modifier.fillMaxWidth().alpha(if (dimmed) 0.35f else 1f)) {
        Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(start = 20.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(t.title, Modifier.weight(1f), style = Type.scaled(16), color = c.fg, maxLines = 2, overflow = TextOverflow.Ellipsis)
            Box(
                handle.size(48.dp).alpha(if (busy) 0.3f else 1f).semantics {
                    contentDescription = reorder
                    if (busy) return@semantics
                    // The finger is not the only way: every move is an action of the handle.
                    val moves = listOf(ArrangeSection.PINNED, ArrangeSection.SETTLED, ArrangeSection.ACTIVE).filter { it != section }.mapNotNull { viewModel.plan(t.id, section, it, null) }
                    customActions = moves.map { m -> CustomAccessibilityAction(m.label) { viewModel.apply(t.id, m); true } } +
                        listOfNotNull(viewModel.step(t.id, true)?.let { upText to it }, viewModel.step(t.id, false)?.let { downText to it }).map { (label, m) -> CustomAccessibilityAction(label) { viewModel.apply(t.id, m); true } }
                },
                Alignment.Center,
            ) { Symbol(Sym.Menu, 20, tint = c.muted) }
        }
        Box(Modifier.align(Alignment.BottomCenter).fillMaxWidth().height(1.dp).background(c.border.copy(alpha = c.border.alpha * 0.6f)))
    }
}

@Composable
private fun MoreSettled(state: ArrangeState, onMore: () -> Unit) = Box(Modifier.fillMaxWidth().clickable(enabled = !state.loading, onClick = onMore).heightIn(min = 48.dp).padding(horizontal = 20.dp), Alignment.CenterStart) {
    Text(
        if (state.loading) stringResource(R.string.arrange_loading) else if (state.loadFailed) stringResource(R.string.arrange_load_failed) else stringResource(R.string.arrange_show_more, state.settledHidden),
        style = Type.scaled(14), color = Fondation.colors.muted,
    )
}
