package app.fondation.android.ui.shell

import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.coerceIn
import androidx.compose.ui.unit.dp
import androidx.compose.ui.zIndex
import app.fondation.android.R
import app.fondation.android.ui.theme.Fondation

/**
 * Line between the content and the pane at its right. A band of 44 dp takes the drag; TalkBack
 * sizes the pane by steps of 24 dp.
 */
@Composable
fun PaneDivider(label: String, width: Dp, range: ClosedRange<Dp>, onWidth: (Dp) -> Unit, onDone: () -> Unit, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    val density = LocalDensity.current
    var dragging by remember { mutableStateOf(false) }
    val now by rememberUpdatedState(width)
    fun resize(by: Dp): Boolean { onWidth((now + by).coerceIn(range.start, range.endInclusive)); onDone(); return true }
    val wide = stringResource(R.string.points_wide, width.value.toInt())
    val wider = stringResource(R.string.pane_wider)
    val narrower = stringResource(R.string.pane_narrower)
    val drag = rememberDraggableState { px -> onWidth((now - with(density) { px.toDp() }).coerceIn(range.start, range.endInclusive)) }
    Box(modifier.width(1.dp).fillMaxHeight().zIndex(1f), Alignment.Center) {
        Box(
            Modifier.requiredWidth(44.dp).fillMaxHeight()
                .draggable(drag, Orientation.Horizontal, onDragStarted = { dragging = true }, onDragStopped = { dragging = false; onDone() })
                .semantics {
                    contentDescription = label
                    stateDescription = wide
                    progressBarRangeInfo = ProgressBarRangeInfo(now.value, range.start.value..range.endInclusive.value)
                    setProgress { resize(if (it > now.value) 24.dp else (-24).dp) }
                    customActions = listOf(CustomAccessibilityAction(wider) { resize(24.dp) }, CustomAccessibilityAction(narrower) { resize((-24).dp) })
                },
            Alignment.Center,
        ) { Box(Modifier.width(if (dragging) 2.dp else 1.dp).fillMaxHeight().background(if (dragging) c.primary else c.chipStrong)) }
    }
}
