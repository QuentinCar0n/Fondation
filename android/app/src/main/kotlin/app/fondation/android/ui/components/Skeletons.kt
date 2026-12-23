package app.fondation.android.ui.components

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion

/** Light band that crosses a placeholder. Still under reduced motion. */
@Composable
fun Modifier.shimmer(color: Color): Modifier {
    if (LocalMotion.current.reduced) return this
    val phase by rememberInfiniteTransition(label = "shimmer").animateFloat(
        -1f, 1f, infiniteRepeatable(tween(1_400, easing = LinearEasing), RepeatMode.Restart), label = "shimmer",
    )
    return clipToBounds().drawWithContent {
        drawContent()
        val start = phase * size.width * 1.5f
        drawRect(Brush.horizontalGradient(listOf(Color.Transparent, color.copy(alpha = 0.55f), Color.Transparent), start, start + size.width / 2))
    }
}

@Composable
fun SkeletonBlock(height: Dp, modifier: Modifier = Modifier, width: Dp? = null, radius: Dp = 6.dp, color: Color = Fondation.data.inset) {
    Box((width?.let { modifier.width(it) } ?: modifier.fillMaxWidth()).height(height).background(color, RoundedCornerShape(radius)))
}

/** Loading state of a data card: blocks of the size of the content. */
@Composable
fun DataSkeleton(modifier: Modifier = Modifier, lines: Int = 2, chart: Boolean = true) {
    val loading = stringResource(R.string.loading)
    Column(
        modifier.fillMaxWidth().clearAndSetSemantics { contentDescription = loading }.shimmer(Fondation.data.card),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        SkeletonBlock(12.dp, width = 90.dp)
        SkeletonBlock(26.dp, width = 140.dp)
        repeat((lines - 1).coerceAtLeast(0)) { SkeletonBlock(10.dp, width = 200.dp) }
        if (chart) SkeletonBlock(72.dp)
    }
}

/** Loading state of a row of a list: a round picture and two lines. */
@Composable
fun RowSkeleton(modifier: Modifier = Modifier) {
    val c = Fondation.colors
    Row(modifier.fillMaxWidth().clearAndSetSemantics {}.padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(12.dp)) {
        SkeletonBlock(28.dp, Modifier, 28.dp, 8.dp, c.chip)
        Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
            SkeletonBlock(12.dp, Modifier, 180.dp, 6.dp, c.chip)
            SkeletonBlock(10.dp, Modifier, 110.dp, 5.dp, c.chip)
        }
    }
}

/**
 * One per list: once its skeleton was on screen, the first rows that replace it appear one after
 * the other. Data that was already there shows at once.
 */
class RevealGate(private val now: () -> Long = System::nanoTime) {
    private var armed = false
    private var startedAt: Long? = null

    fun skeletonShown() { armed = true; startedAt = null }

    fun wantsReveal(index: Int): Boolean {
        if (!armed || index >= FIRST_SCREEN_ROWS) return false
        val start = startedAt ?: return true
        return now() - start < 500_000_000
    }

    fun revealStarted() { if (startedAt == null) startedAt = now() }

    companion object {
        const val FIRST_SCREEN_ROWS = 12
        const val STAGGER_MS = 18
    }
}

/** A row that replaces row [index] of a skeleton: it fades in and settles 4 dp upward. */
@Composable
fun SkeletonReveal(index: Int, gate: RevealGate, modifier: Modifier = Modifier, skeleton: @Composable () -> Unit = {}, content: @Composable () -> Unit) {
    val reveals = remember { gate.wantsReveal(index) }
    val progress = remember { Animatable(if (reveals) 0f else 1f) }
    val motion = LocalMotion.current
    LaunchedEffect(Unit) {
        if (!reveals) return@LaunchedEffect
        gate.revealStarted()
        progress.animateTo(1f, motion.swap(index * RevealGate.STAGGER_MS))
    }
    Box(modifier) {
        if (progress.value < 1f) Box(Modifier.graphicsLayer { alpha = 1f - progress.value }.clearAndSetSemantics {}) { skeleton() }
        Box(
            Modifier.graphicsLayer {
                alpha = progress.value
                translationY = if (motion.reduced) 0f else (1f - progress.value) * 4.dp.toPx()
            },
        ) { content() }
    }
}
