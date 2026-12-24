package app.fondation.android.ui.thread.list

import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.thread.feed.FeedItem
import app.fondation.android.ui.thread.feed.ReplyItem
import app.fondation.android.ui.thread.feed.RowItem
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filter

/**
 * Where the reader is in a thread, and what a change of the list does to it.
 *
 * - At the end, the list stays at the end: a reply grows, the keyboard opens, a message comes.
 * - Anywhere else nothing moves: the row at the top of the screen keeps its place, also when older
 *   messages join above it.
 *
 * The changes are asked with `requestScrollToItem`, applied in the layout of the same frame: no
 * jump is ever drawn.
 */
@Stable
class FeedScroll(val list: LazyListState, private val endPx: Float, private val farPx: Float, opened: Boolean, following: Boolean) {
    /** The first position was chosen: end, question, last message or saved place. */
    var opened by mutableStateOf(opened)
        internal set
    /** The end is held. Only the reader moving up lets it go. */
    var following by mutableStateOf(following)
        internal set
    /** An item a search or a quote asked for, marked for two seconds. */
    var marked by mutableStateOf<String?>(null)
        internal set

    private var keys: List<FeedItem> = emptyList()
    /** Heights already seen, to know how far the end is when it is not on screen. */
    private val heights = HashMap<Any, Int>()

    /** Pixels between the bottom of the screen and the end. */
    private val distance: Float by derivedStateOf {
        val info = list.layoutInfo
        val last = info.visibleItemsInfo.lastOrNull() ?: return@derivedStateOf 0f
        var below = (last.offset + last.size - (info.viewportEndOffset - info.afterContentPadding)).toFloat()
        var i = last.index + 1
        while (i < info.totalItemsCount && below <= farPx) {
            below += heights[keys.getOrNull(i)?.key ?: i] ?: UNSEEN_PX
            i++
        }
        below
    }

    /** More than 240 dp from the end: "Scroll to end" shows. */
    val far: Boolean by derivedStateOf { distance > farPx }
    val atEnd: Boolean get() = distance <= endPx

    /** The reader's own moves: up lets the end go at once, even while a reply grows. */
    val connection = object : NestedScrollConnection {
        override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
            if (source == NestedScrollSource.UserInput && available.y > 0f) release()
            return Offset.Zero
        }

        override suspend fun onPostFling(consumed: Velocity, available: Velocity): Velocity {
            settle()
            return Velocity.Zero
        }
    }

    /** Where the thread opens: a row and how far past its top, or null for its end. Asked once, with the first page. */
    internal var opening: ((List<FeedItem>) -> Pair<String, Int>?)? = null

    private fun release() { following = false }
    private fun settle() { following = atEnd }

    /** Before the layout of a new list. */
    internal fun apply(items: List<FeedItem>) {
        val before = keys
        keys = items
        if (items.isEmpty()) return
        if (!opened) {
            opened = true
            opening?.invoke(items)?.let { (key, offset) -> if (hold(key, offset)) return }
        }
        if (following) { toEnd(); return }
        if (before === items || before.isEmpty()) return
        // A fixed row (header, "Load earlier activity") and a day keep their place in the list, not on
        // the screen: the first message on screen is the one to hold.
        val shown = list.layoutInfo.visibleItemsInfo
        val top = shown.firstOrNull() ?: return
        if (before.getOrNull(top.index).isMessage()) return
        val held = shown.firstOrNull { before.getOrNull(it.index).isMessage() } ?: return
        val at = items.indexOfFirst { it.key == held.key }
        if (at >= 0 && at != held.index) list.requestScrollToItem(at, -held.offset)
    }

    private fun FeedItem?.isMessage() = this is RowItem || this is ReplyItem

    /** After each layout. */
    internal fun measured() { list.layoutInfo.visibleItemsInfo.forEach { heights[it.key] = it.size } }

    internal fun toEnd() { if (keys.isNotEmpty()) list.requestScrollToItem(keys.lastIndex, PAST_THE_END) }

    /** "Scroll to end", "3 new messages", the status line. */
    suspend fun scrollToEnd(animated: Boolean) {
        if (keys.isEmpty()) return
        following = true
        if (animated) list.animateScrollToItem(keys.lastIndex, PAST_THE_END) else toEnd()
        following = true
    }

    /** What the reader has at the top of the screen: the row, and how much of it is above, in pixels. */
    internal fun place(): Triple<FeedItem, Int, Int>? {
        val top = list.firstVisibleItemIndex
        val item = keys.getOrNull(top) ?: return null
        if (item !is ReplyItem || item.first) return Triple(item, list.firstVisibleItemScrollOffset, top)
        // A piece of a long reply: counted from the top of the reply.
        val above = (top - item.part until top).sumOf { heights[keys[it].key] ?: UNSEEN_PX }
        return Triple(item, above + list.firstVisibleItemScrollOffset, top)
    }

    /** Puts a row at the top, [offsetPx] past its top, and holds it there. */
    internal fun hold(key: String, offsetPx: Int): Boolean {
        val at = keys.indexOfFirst { it.key == key }
        if (at < 0) return false
        following = false
        list.requestScrollToItem(at, offsetPx)
        return true
    }

    /** Shows a row in the middle of the screen, then marks it for two seconds. */
    suspend fun center(key: String, animated: Boolean) {
        val at = keys.indexOfFirst { it.key == key }
        if (at < 0) return
        following = false
        val room = list.layoutInfo.let { it.viewportEndOffset - it.afterContentPadding }
        if (animated) list.animateScrollToItem(at, -room / 3) else list.scrollToItem(at, -room / 3)
        // The size of the row is known now: its middle goes to the middle.
        val info = list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == at } ?: return
        val off = info.offset + info.size / 2f - room / 2f
        // A row taller than the screen shows its beginning.
        if (info.size < room && kotlin.math.abs(off) > endPx) list.scroll { scrollBy(off) }
        else if (info.size >= room) list.scrollToItem(at, 0)
        marked = key
    }

    companion object {
        /** Past any row: the list stops at its end. Not the largest number, which overflows inside the list. */
        private const val PAST_THE_END = 1_000_000
        private const val UNSEEN_PX = 300

        fun saver(list: LazyListState, endPx: Float, farPx: Float) = listSaver<FeedScroll, Boolean>(
            save = { listOf(it.opened, it.following) }, restore = { FeedScroll(list, endPx, farPx, it[0], it[1]) },
        )
    }
}

@Composable
fun rememberFeedScroll(): FeedScroll {
    val list = rememberLazyListState()
    val density = LocalDensity.current
    val end = with(density) { 2.dp.toPx() }
    val far = with(density) { 240.dp.toPx() }
    val scroll = rememberSaveable(list, saver = FeedScroll.saver(list, end, far)) { FeedScroll(list, end, far, opened = false, following = true) }
    LaunchedEffect(scroll) {
        // A drag that ends without a fling, a scroll asked by TalkBack or by a mouse.
        snapshotFlow { list.isScrollInProgress }.distinctUntilChanged().filter { !it }.collect { if (scroll.opened) scroll.following = scroll.atEnd }
    }
    LaunchedEffect(scroll) {
        // A picture or a font that changes the height of a row, without a change of the list.
        snapshotFlow { list.layoutInfo }.collect {
            scroll.measured()
            if (scroll.following && !list.isScrollInProgress && list.canScrollForward) scroll.toEnd()
        }
    }
    LaunchedEffect(scroll.marked) { if (scroll.marked != null) { kotlinx.coroutines.delay(2_000); scroll.marked = null } }
    return scroll
}
