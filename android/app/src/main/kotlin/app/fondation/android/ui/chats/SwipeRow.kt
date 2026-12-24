package app.fondation.android.ui.chats

import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.rememberHaptics
import kotlinx.coroutines.launch

/** A button under a swiped row. [spoken] is its name for TalkBack, given as an action of the row. */
class SwipeButton(val symbol: Sym, val tint: Color, val spoken: String, val run: () -> Unit)

/** Which row shows its buttons. One per list: opening a row closes the last one. */
class SwipeState { var open by mutableStateOf<Any?>(null) }

private val ButtonWidth = 72.dp

/**
 * Row that slides to show at most two buttons on each side. The first button of a side is at the
 * edge: a long swipe runs it, a short one leaves the buttons on screen for a tap.
 */
@Composable
fun SwipeRow(id: Any, state: SwipeState, leading: List<SwipeButton>, trailing: List<SwipeButton>, modifier: Modifier = Modifier, enabled: Boolean = true, content: @Composable () -> Unit) {
    val density = LocalDensity.current
    val scope = rememberCoroutineScope()
    val haptics = rememberHaptics()
    val motion = LocalMotion.current
    val x = remember(id) { Animatable(0f) }
    var width by remember { mutableStateOf(1) }
    var armed by remember { mutableStateOf(false) }
    val lead by rememberUpdatedState(leading)
    val trail by rememberUpdatedState(trailing)
    val button = with(density) { ButtonWidth.toPx() }
    fun full(at: Float) = kotlin.math.abs(at) > width * FULL_SWIPE
    fun close() { if (state.open == id) state.open = null; scope.launch { x.animateTo(0f, motion.snappy()) } }
    LaunchedEffect(state.open, enabled) { if ((state.open != id || !enabled) && x.value != 0f && !x.isRunning) x.animateTo(0f, motion.snappy()) }
    val drag = rememberDraggableState { delta ->
        scope.launch {
            val next = (x.value + delta).coerceIn(if (trail.isEmpty()) 0f else -width.toFloat(), if (lead.isEmpty()) 0f else width.toFloat())
            x.snapTo(next)
            // One tick when the row passes the point where letting go acts, and one when it comes back.
            if (full(next) != armed) { armed = full(next); haptics.play(HapticLevel.Select) }
        }
    }
    Box(
        modifier.fillMaxWidth().clipToBounds().onSizeChanged { width = it.width }.draggable(
            drag, Orientation.Horizontal, enabled = enabled,
            onDragStarted = { state.open = id },
            onDragStopped = { speed ->
                val at = x.value
                val side = if (at > 0) lead else trail
                val shown = button * side.size
                armed = false
                when {
                    side.isEmpty() -> close()
                    full(at) -> { close(); side.first().run() }
                    kotlin.math.abs(at + speed * 0.1f) > shown / 2 && at * speed >= 0 -> x.animateTo(if (at > 0) shown else -shown, motion.snappy())
                    else -> close()
                }
            },
        ),
    ) {
        if (x.value != 0f) {
            val onLead = x.value > 0
            Row(
                // The buttons are actions of the row for TalkBack: here they would be read twice.
                Modifier.matchParentSize().clearAndSetSemantics {}, if (onLead) Arrangement.Start else Arrangement.End,
            ) {
                val shown = if (onLead) lead else trail.reversed()
                val edge = if (onLead) shown.firstOrNull() else shown.lastOrNull()
                shown.forEach { b ->
                    val stretched = armed && b == edge
                    if (armed && !stretched) return@forEach
                    Box(
                        Modifier.fillMaxHeight().then(if (stretched) Modifier.weight(1f) else Modifier.width(ButtonWidth)).background(b.tint)
                            .pressable({ close(); b.run() }),
                        if (!stretched) Alignment.Center else if (onLead) Alignment.CenterStart else Alignment.CenterEnd,
                    ) { Box(Modifier.width(ButtonWidth), Alignment.Center) { Symbol(b.symbol, 18, tint = Color.White) } }
                }
            }
        }
        Box(Modifier.graphicsLayer { translationX = x.value }.background(Fondation.colors.screen)) { content() }
    }
}

private const val FULL_SWIPE = 0.55f
