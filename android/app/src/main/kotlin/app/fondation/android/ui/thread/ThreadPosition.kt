package app.fondation.android.ui.thread

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import app.fondation.android.AppGraph
import app.fondation.android.data.LocalSettings
import app.fondation.android.ui.theme.HapticMoment as Moment
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.thread.feed.FeedItem
import app.fondation.android.ui.thread.feed.ReplyItem
import app.fondation.android.ui.thread.feed.RowItem
import app.fondation.android.ui.thread.feed.ThreadKeys
import app.fondation.android.ui.thread.feed.firstItemId
import app.fondation.android.ui.thread.list.FeedScroll
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.ScrollRestorePage
import uniffi.fondation_client_core.ScrollRestorePlan
import uniffi.fondation_client_core.ThreadScrollPosition
import uniffi.fondation_client_core.TimelineRow
import uniffi.fondation_client_core.TimelineRowContent
import uniffi.fondation_client_core.HapticMoment
import uniffi.fondation_client_core.scrollRestorePlan
import uniffi.fondation_client_core.hapticTurnEnd

private val FeedItem.row: TimelineRow? get() = when (this) { is RowItem -> row; is ReplyItem -> row; else -> null }

/** The key of the row that holds an item, alone or in a fold. */
internal fun List<FeedItem>.keyOf(itemId: String): String? = firstOrNull { i ->
    when (val c = i.row?.content) {
        is TimelineRowContent.Item -> c.entry.itemId == itemId
        is TimelineRowContent.Work -> c.work.firstItemId == itemId || c.work.entries.any { it.itemId == itemId }
        is TimelineRowContent.Agents -> c.entries.any { it.itemId == itemId }
        null -> false
    }
}?.key

/**
 * Where a thread opens: at its end; at the question it waits on; at the last message of the user
 * with that setting; or, after a crash, where the reader was. Then keeps the place in memory.
 */
@Composable
fun ThreadPosition(vm: ThreadViewModel, scroll: FeedScroll, graph: AppGraph) {
    val settings = LocalSettings.current
    val density = LocalDensity.current
    val memory = remember(graph, settings) { graph.scrollMemory(settings) }
    val margin = with(density) { 8.dp.roundToPx() }
    if (!scroll.opened && scroll.opening == null) scroll.opening = { items ->
        val feed = vm.feed.state.value
        val question = feed.status?.answerItemId?.let(items::keyOf)
        val last = feed.lastUserRow?.takeIf { settings.bool(ThreadKeys.OPEN_AT_LAST_MESSAGE) }
        (question ?: last)?.let { it to -margin }
    }
    LaunchedEffect(vm.threadId) {
        val machine = graph.repository.currentMachine().orEmpty()
        if (!scroll.opened) memory.target(vm.threadId, machine)?.let { scroll.opening = { null }; restore(vm, scroll, it) { dp -> with(density) { dp.dp.roundToPx() } } }
        memory.done(vm.threadId)
        snapshotFlow { Triple(scroll.list.firstVisibleItemIndex, scroll.list.firstVisibleItemScrollOffset, scroll.atEnd) }.collectLatest { (_, _, atEnd) ->
            // A place is worth keeping once the reader stops on it.
            delay(100)
            val (item, offset) = scroll.place() ?: return@collectLatest
            val row = item.row
            memory.note(
                ThreadScrollPosition(
                    vm.threadId, machine, row?.id ?: item.key, row?.firstItemId(), row?.lastOrdinal,
                    offset = with(density) { offset.toDp().value.toDouble() }, atEnd = atEnd, savedAtMs = System.currentTimeMillis(),
                ),
            )
        }
    }
}

/** Follows the plan of the core until the row is there: waits for the machine, loads up to five earlier pages. */
private suspend fun restore(vm: ThreadViewModel, scroll: FeedScroll, saved: ThreadScrollPosition, px: (Float) -> Int) {
    val start = System.currentTimeMillis()
    var loads = 0u
    while (true) {
        val waited = System.currentTimeMillis() - start
        val feed = vm.feed.state.value
        if (feed.ready) {
            // The reader moved: their place is where they are now.
            if (scroll.opened && !scroll.following) return
            val rows = withContext(Dispatchers.Default) { vm.feed.scrollRows() }
            when (val plan = scrollRestorePlan(saved, ScrollRestorePage(rows, feed.firstOrdinal, feed.page?.hasEarlier == true, feed.cached, waited, loads))) {
                // The row is here, its text is still being read.
                is ScrollRestorePlan.Row -> if (!feed.complete && feed.items.none { it.key == plan.id }) Unit else {
                    snapshotFlow { scroll.opened }.first { it }
                    if (scroll.hold(plan.id, px(plan.offset.toFloat()))) return
                }
                ScrollRestorePlan.LoadEarlier -> { loads++; CompletableDeferred<Unit>().also { done -> vm.loadEarlier { done.complete(Unit) } }.await(); delay(100); continue }
                ScrollRestorePlan.Bottom -> return
                ScrollRestorePlan.Wait -> Unit
            }
        } else if (waited > 15_000) return
        delay(150)
    }
}

/** Scrolls to a message, loading earlier pages when it is older than what is here. False: it is not in the thread. */
internal suspend fun jump(vm: ThreadViewModel, scroll: FeedScroll, itemId: String, animated: Boolean): Boolean {
    repeat(6) {
        if (vm.feed.state.value.items.keyOf(itemId) == null) vm.feed.state.first { it.complete }
        val key = vm.feed.state.value.items.keyOf(itemId) ?: withContext(Dispatchers.Default) { vm.feed.scrollRows().firstOrNull { itemId in it.itemIds }?.id }
        if (key != null) { scroll.center(key, animated); return true }
        if (vm.feed.state.value.page?.hasEarlier != true) return false
        CompletableDeferred<Unit>().also { done -> vm.loadEarlier { done.complete(Unit) } }.await()
        delay(150)
    }
    return false
}

/** One light success at the end of a turn of the open thread, an error when it failed. The app must be in front. */
@Composable
fun TurnEndHaptics(status: String?, runId: String?) {
    val haptics = rememberHaptics()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var before by remember { mutableStateOf(status to runId) }
    var felt by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(status, runId) {
        val (old, run) = before
        before = status to runId
        if (old == null || status == null || !lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) return@LaunchedEffect
        val end = hapticTurnEnd(old, status) ?: return@LaunchedEffect
        val id = run ?: runId
        if (id != null && id == felt) return@LaunchedEffect
        felt = id
        haptics.play(if (end == HapticMoment.TURN_DONE) Moment.TurnDone else Moment.Failure)
    }
}
