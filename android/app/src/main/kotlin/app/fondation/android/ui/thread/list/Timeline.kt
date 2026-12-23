package app.fondation.android.ui.thread.list

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.thread.feed.FeedItem
import app.fondation.android.ui.thread.feed.ReplyItem

/** Widest column of a thread: a tablet centers it. */
val FeedColumn = 736.dp
private val FeedTop = 24.dp
private val FeedBottom = 12.dp
/** Between two pieces of one reply: the space between its blocks. */
val BlockGap = 14.dp

/** The rows of a thread, from under the header to under the composer. [padding] is what those two cover. */
@Composable
fun Timeline(items: List<FeedItem>, scroll: FeedScroll, padding: PaddingValues, modifier: Modifier = Modifier, row: @Composable (FeedItem) -> Unit) {
    // Before the layout, so the place of the reader and the new rows are drawn together.
    SideEffect { scroll.apply(items) }
    val direction = LocalLayoutDirection.current
    BoxWithConstraints(modifier.fillMaxSize()) {
        val sides = sidePadding(maxWidth - padding.calculateStartPadding(direction) - padding.calculateEndPadding(direction))
        LazyColumn(
            Modifier.fillMaxSize().testTag("fd.thread.view").nestedScroll(scroll.connection), scroll.list,
            PaddingValues(
                start = sides + padding.calculateStartPadding(direction), end = sides + padding.calculateEndPadding(direction),
                top = padding.calculateTopPadding() + FeedTop, bottom = padding.calculateBottomPadding() + FeedBottom,
            ),
        ) {
            items(items.size, key = { items[it].key }, contentType = { items[it].type }) { i ->
                val item = items[i]
                Box(Modifier.fillMaxWidth().gapBelow(if (item is ReplyItem && !item.last) BlockGap else Dimens.timelineGap).mark(scroll.marked == item.key)) { row(item) }
            }
        }
    }
}

private fun sidePadding(width: Dp): Dp = maxOf(12.dp, (width - FeedColumn) / 2)

/** Space under a row. A row that draws nothing takes none. */
internal fun Modifier.gapBelow(gap: Dp): Modifier = layout { measurable, constraints ->
    val placed = measurable.measure(constraints)
    val height = if (placed.height <= 1.5.dp.toPx()) placed.height else placed.height + gap.roundToPx()
    layout(placed.width, height) { placed.place(0, 0) }
}

@Composable
private fun Modifier.mark(on: Boolean): Modifier =
    if (on) background(Fondation.colors.primary.copy(alpha = 0.10f), RoundedCornerShape(12.dp)) else this
