package app.fondation.android.ui.data

import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.theme.DataHue
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import uniffi.fondation_client_core.chartDial
import uniffi.fondation_client_core.chartRingFraction
import uniffi.fondation_client_core.chartRingLayout
import uniffi.fondation_client_core.chartRingPercent

/** 0 to 1 once, when the view appears. */
@Composable
internal fun rememberFill(): Float {
    val motion = LocalMotion.current
    val fill = remember { Animatable(if (motion.reduced) 1f else 0f) }
    LaunchedEffect(Unit) { fill.animateTo(1f, motion.fill()) }
    return fill.value
}

data class Ring(val label: String, val value: Double, val goal: Double, val hue: DataHue)

/** One to three rings, the outermost first. The track always shows and a ring never passes full. */
@Composable
fun RingGauge(rings: List<Ring>, modifier: Modifier = Modifier, diameter: Dp = 120.dp, center: @Composable () -> Unit = {}) {
    val shown = rings.take(3)
    val layout = chartRingLayout(diameter.value.toDouble(), shown.size.toUInt())
    val fill = rememberFill()
    val colors = shown.map { Fondation.data.hue(it.hue) }
    val spoken = shown.map { stringResource(R.string.data_ring, it.label, chartRingPercent(it.value, it.goal)) }.joinToString(". ")
    Box(modifier.size(diameter).clearAndSetSemantics { contentDescription = spoken }, Alignment.Center) {
        Canvas(Modifier.fillMaxSize()) {
            val width = layout.stroke.dp.toPx()
            shown.forEachIndexed { i, ring ->
                val inset = layout.insets[i].dp.toPx()
                val box = Size(size.width - 2 * inset, size.height - 2 * inset)
                drawArc(colors[i].track, 0f, 360f, false, Offset(inset, inset), box, style = Stroke(width))
                val fraction = chartRingFraction(ring.value, ring.goal).toFloat() * fill
                if (fraction > 0.001f) rotate(-90f) {
                    // The sweep starts a little before the arc, so the round cap has the first color.
                    val brush = Brush.sweepGradient(0f to colors[i].sweepStart, fraction.coerceAtLeast(0.01f) to colors[i].mark, 1f to colors[i].sweepStart)
                    drawArc(brush, 0f, 360 * fraction, false, Offset(inset, inset), box, style = Stroke(width, cap = StrokeCap.Round))
                }
            }
        }
        Box(Modifier.padding(layout.centerPadding.dp)) { center() }
    }
}

/** A single ring with a value and a caption in its center. */
@Composable
fun LabeledRing(ring: Ring, text: String, modifier: Modifier = Modifier, caption: String? = null, diameter: Dp = 96.dp) {
    RingGauge(listOf(ring), modifier, diameter) {
        Column(horizontalAlignment = Alignment.CenterHorizontally) {
            Text(text, style = Type.scaled(diameter.value * 0.24f, FontWeight.Bold, FontDesign.Rounded).tabular(), color = Fondation.data.primary, maxLines = 1)
            caption?.let {
                Text(it, style = Type.scaled(maxOf(10f, diameter.value * 0.1f), FontWeight.SemiBold), color = Fondation.data.secondary, maxLines = 1)
            }
        }
    }
}

/** Open dial of 270 degrees, with optional marks across its track (from 0 to 1). */
@Composable
fun ProgressArc(
    fraction: Double,
    label: String,
    modifier: Modifier = Modifier,
    hue: DataHue = DataHue.Accent,
    lineWidth: Dp = 10.dp,
    ticks: List<Double> = emptyList(),
    center: @Composable () -> Unit = {},
) {
    val colors = Fondation.data.hue(hue)
    val mark = Fondation.data.card
    val fill = rememberFill()
    val percent = chartDial(fraction, emptyList(), 1.0, 1.0, 1.0).spoken
    Box(modifier.clearAndSetSemantics { contentDescription = label; stateDescription = percent }, Alignment.Center) {
        Canvas(Modifier.fillMaxSize().padding(lineWidth / 2)) {
            val dial = chartDial(fraction, ticks, size.width.toDouble(), size.height.toDouble(), lineWidth.toPx().toDouble())
            val r = dial.radius.toFloat()
            val origin = Offset(dial.center.x.toFloat() - r, dial.center.y.toFloat() - r)
            val stroke = Stroke(lineWidth.toPx(), cap = StrokeCap.Round)
            drawArc(colors.track, 135f, 270f, false, origin, Size(2 * r, 2 * r), style = stroke)
            val sweep = (dial.fraction * 270 * fill).toFloat()
            if (dial.fraction > 0.001) {
                drawArc(Brush.linearGradient(listOf(colors.sweepStart, colors.mark), Offset(origin.x, size.height / 2), Offset(origin.x + 2 * r, size.height / 2)), 135f, sweep, false, origin, Size(2 * r, 2 * r), style = stroke)
            }
            dial.ticks.forEach { t ->
                drawLine(mark, Offset(t.from.x.toFloat(), t.from.y.toFloat()), Offset(t.to.x.toFloat(), t.to.y.toFloat()), 2.dp.toPx(), StrokeCap.Round)
            }
        }
        Box(Modifier.padding(lineWidth + 6.dp)) { center() }
    }
}
