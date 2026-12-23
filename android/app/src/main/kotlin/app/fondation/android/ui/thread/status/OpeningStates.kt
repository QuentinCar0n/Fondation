package app.fondation.android.ui.thread.status

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.Paint
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.list.FeedColumn
import kotlinx.coroutines.delay

/** A piece of the fake conversation: the widths of its lines, as parts of what holds them. */
private sealed interface Shape {
    class Said(vararg val lines: Float) : Shape
    class Told(vararg val lines: Float) : Shape
    class Did(val line: Float) : Shape
    class Wrote(vararg val lines: Float) : Shape
}

private val Script = listOf(
    Shape.Said(0.66f), Shape.Told(0.95f, 0.89f, 0.97f, 0.48f), Shape.Did(0.44f), Shape.Did(0.31f), Shape.Told(0.92f, 0.7f),
    Shape.Wrote(0.52f, 0.78f, 0.64f, 0.36f), Shape.Said(0.82f, 0.44f), Shape.Told(0.96f, 0.85f, 0.91f, 0.94f, 0.58f), Shape.Did(0.38f), Shape.Told(0.88f, 0.4f),
)

/**
 * The shape of a conversation while the first page of a thread comes, from the composer up. It waits
 * 150 ms: a fast load shows nothing. Drawn in one layer, a sweep of light crosses it.
 */
@Composable
fun ThreadSkeleton(modifier: Modifier = Modifier) {
    val motion = LocalMotion.current
    var late by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) { delay(150); late = true }
    val shown by animateFloatAsState(if (late) 1f else 0f, if (motion.reduced) motion.fade() else tween(250), label = "skeleton")
    val sweep: State<Float>? = if (motion.reduced) null
    else rememberInfiniteTransition(label = "sweep").animateFloat(-1f, 1f, infiniteRepeatable(tween(2_200, easing = LinearEasing)), label = "sweep")
    val label = stringResource(R.string.opening_thread)
    val state = stringResource(R.string.loading_conversation)
    val ink = Fondation.colors.fg
    Canvas(
        modifier.fillMaxSize().testTag("fd.thread.skeleton").clearAndSetSemantics { contentDescription = label; stateDescription = state }
            .graphicsLayer { alpha = shown; compositingStrategy = CompositingStrategy.Offscreen },
    ) {
        drawRect(ink.copy(alpha = 0.11f))
        sweep?.let {
            val w = size.width * 0.9f
            val x = size.width / 2 + it.value * size.width - w / 2
            drawRect(
                Brush.horizontalGradient(0f to Color.Transparent, 0.35f to ink.copy(alpha = 0.07f), 0.5f to ink.copy(alpha = 0.11f), 0.65f to ink.copy(alpha = 0.07f), 1f to Color.Transparent, startX = x, endX = x + w),
            )
        }
        // What was drawn stays only where the conversation is.
        drawIntoCanvas { canvas ->
            canvas.saveLayer(Rect(Offset.Zero, size), Paint().apply { blendMode = BlendMode.DstIn })
            conversation()
            canvas.restore()
        }
        drawRect(Brush.verticalGradient(0f to Color.Transparent, 0.22f to Color.Black, 1f to Color.Black), blendMode = BlendMode.DstIn)
    }
}

private fun DrawScope.conversation() {
    val column = minOf(size.width - 24.dp.toPx(), FeedColumn.toPx())
    val left = (size.width - column) / 2
    var bottom = size.height
    var i = Script.lastIndex
    while (bottom > 0) {
        bottom -= block(Script[i], left, bottom, column) + 24.dp.toPx()
        i = if (i == 0) Script.lastIndex else i - 1
    }
}

/** Draws a block that ends at [bottom] and gives its height. */
private fun DrawScope.block(shape: Shape, left: Float, bottom: Float, column: Float): Float {
    fun line(x: Float, y: Float, w: Float, h: Float, alpha: Float) =
        drawRoundRect(Color.Black, Offset(x, y), Size(maxOf(24.dp.toPx(), w), h), CornerRadius(h / 2), alpha = alpha)
    val gap = 10.dp.toPx()
    fun height(n: Int, h: Float) = n * h + (n - 1) * gap
    return when (shape) {
        is Shape.Said -> {
            val h = 10.dp.toPx()
            val inner = height(shape.lines.size, h)
            val w = column * 0.62f * shape.lines.max() + 32.dp.toPx()
            val all = inner + 28.dp.toPx()
            val x = left + column - w
            drawRoundRect(Color.Black, Offset(x, bottom - all), Size(w, all), CornerRadius(20.dp.toPx()), alpha = 0.5f)
            shape.lines.forEachIndexed { n, l -> line(x + 16.dp.toPx(), bottom - all + 14.dp.toPx() + n * (h + gap), column * 0.62f * l, h, 1f) }
            all
        }
        is Shape.Told -> {
            val h = 10.dp.toPx()
            val all = height(shape.lines.size, h)
            shape.lines.forEachIndexed { n, l -> line(left, bottom - all + n * (h + gap), column * l, h, 0.72f) }
            all
        }
        is Shape.Did -> {
            val side = 14.dp.toPx()
            val h = 9.dp.toPx()
            val y = bottom - side + (side - h) / 2
            drawRoundRect(Color.Black, Offset(left, bottom - side), Size(side, side), CornerRadius(4.dp.toPx()), alpha = 0.6f)
            line(left + side + gap, y, column * shape.line, h, 0.6f)
            line(left + side + gap * 2 + column * shape.line, y, column * 0.12f, h, 0.35f)
            side
        }
        is Shape.Wrote -> {
            val h = 8.dp.toPx()
            val pad = 16.dp.toPx()
            val all = height(shape.lines.size, h) + pad * 2
            drawRoundRect(Color.Black, Offset(left, bottom - all), Size(column, all), CornerRadius(14.dp.toPx()), alpha = 0.32f)
            shape.lines.forEachIndexed { n, l -> line(left + pad + if (n == 1 || n == 2) 18.dp.toPx() else 0f, bottom - all + pad + n * (h + gap), (column - pad * 2) * l, h, 0.7f) }
            all
        }
    }
}

/** The first page keeps failing. The loads go on behind it. */
@Composable
fun LoadFailed(message: String, modifier: Modifier = Modifier, onRetry: () -> Unit) {
    val c = Fondation.colors
    Box(modifier.fillMaxSize().testTag("fd.thread.loadFailed"), Alignment.Center) {
        Column(Modifier.widthIn(max = 420.dp).verticalScroll(rememberScrollState()).padding(24.dp), Arrangement.spacedBy(10.dp), Alignment.CenterHorizontally) {
            Symbol(Sym.FailedBubble, 28, tint = c.muted)
            Text(stringResource(R.string.chat_load_failed), style = Type.dynamic(17, FontWeight.SemiBold), color = c.fg, textAlign = TextAlign.Center)
            Text(message, style = Type.dynamic(15), color = c.muted, textAlign = TextAlign.Center, maxLines = 4, overflow = TextOverflow.Ellipsis)
            CapsuleButton(stringResource(R.string.retry), onRetry, Modifier.testTag("fd.thread.loadRetry"), size = 15, readable = true)
        }
    }
}
