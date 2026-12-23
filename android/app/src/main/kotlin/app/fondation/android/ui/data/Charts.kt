package app.fondation.android.ui.data

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.awaitHorizontalTouchSlopOrCancellation
import androidx.compose.foundation.gestures.horizontalDrag
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.theme.DataHue
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.log10
import kotlin.math.pow
import uniffi.fondation_client_core.ChartPathStep
import uniffi.fondation_client_core.ChartSparklineStyle
import uniffi.fondation_client_core.ChartTrendOptions
import uniffi.fondation_client_core.ChartTrendPoint
import uniffi.fondation_client_core.ChartTrendStyle
import uniffi.fondation_client_core.chartAverageLabelSlot
import uniffi.fondation_client_core.chartSparkline
import uniffi.fondation_client_core.chartTrend

private fun List<ChartPathStep>.toPath() = Path().also { path ->
    forEach { step ->
        when (step) {
            is ChartPathStep.Move -> path.moveTo(step.to.x.toFloat(), step.to.y.toFloat())
            is ChartPathStep.Line -> path.lineTo(step.to.x.toFloat(), step.to.y.toFloat())
            is ChartPathStep.Quad -> path.quadraticTo(step.control.x.toFloat(), step.control.y.toFloat(), step.to.x.toFloat(), step.to.y.toFloat())
            ChartPathStep.Close -> path.close()
        }
    }
}

/** Chart the size of a word, without axes. Silent for TalkBack: the text beside it says the value. */
@Composable
fun Sparkline(values: List<Double>, modifier: Modifier = Modifier, hue: DataHue = DataHue.Accent, bars: Boolean = false, zeroBased: Boolean? = null) {
    val dark = Fondation.colors.dark
    val mark = Fondation.data.hue(hue).mark
    val card = Fondation.data.card
    Canvas(modifier.clearAndSetSemantics {}) {
        // In dp, so the margins of the core keep their size.
        val spark = chartSparkline(values, if (bars) ChartSparklineStyle.BARS else ChartSparklineStyle.LINE, size.width.toDp().value.toDouble(), size.height.toDp().value.toDouble(), zeroBased)
        drawContext.transform.scale(density, density, Offset.Zero)
        spark.bars.forEach {
            drawRoundRect(
                mark.copy(alpha = if (it.last) 1f else if (dark) 0.78f else 0.55f), Offset(it.x.toFloat(), it.y.toFloat()),
                Size(it.width.toFloat(), it.height.toFloat()), CornerRadius(it.cornerRadius.toFloat()),
            )
        }
        if (spark.line.isNotEmpty()) {
            drawPath(spark.area.toPath(), Brush.verticalGradient(listOf(mark.copy(alpha = if (dark) 0.28f else 0.2f), mark.copy(alpha = 0f)), 0f, size.height / density))
            drawPath(spark.line.toPath(), mark, style = Stroke(1.75f, cap = StrokeCap.Round, join = StrokeJoin.Round))
            spark.points.lastOrNull()?.let {
                val at = Offset(it.x.toFloat(), it.y.toFloat())
                drawCircle(card, 3.25f, at)
                drawCircle(mark, 2.5f, at)
            }
        }
    }
}

/** Bars or a line over days, with the average, a goal and the value under the finger. */
@Composable
fun TrendChart(
    points: List<ChartTrendPoint>,
    title: String,
    modifier: Modifier = Modifier,
    hue: DataHue = DataHue.Accent,
    line: Boolean = false,
    zeroBased: Boolean? = null,
    showsAverage: Boolean = true,
    goal: Double? = null,
    compact: Boolean = false,
    valueText: (Double) -> String = { "%,.0f".format(it) },
    dateText: (Long) -> String = ::shortDay,
) {
    var selection by remember(points) { mutableStateOf<Long?>(null) }
    val trend = remember(points, line, zeroBased, showsAverage, goal, selection) {
        chartTrend(points, ChartTrendOptions(if (line) ChartTrendStyle.LINE else ChartTrendStyle.BAR, zeroBased, showsAverage, goal, selection))
    }
    val d = Fondation.data
    val dark = Fondation.colors.dark
    val colors = d.hue(hue)
    val measure = rememberTextMeasurer()
    val axis = DataType.caption2
    val strong = Type.dynamic(11, FontWeight.SemiBold).tabular()
    val calloutValue = Type.dynamic(15, FontWeight.SemiBold, FontDesign.Rounded).tabular()
    val average = trend.average?.let { stringResource(R.string.data_average, valueText(it)) }
    val goalText = goal?.let { stringResource(R.string.data_goal, valueText(it)) }
    val spoken = trend.average?.let { stringResource(R.string.data_average_spoken, valueText(it)) }.orEmpty()
    val picked = trend.selected?.let { trend.points[it.toInt()] }
    val pickedText = picked?.let { "${dateText(it.dateMs)}, ${valueText(it.value)}" }
    val table = trend.points.takeLast(14).joinToString(". ") { "${dateText(it.dateMs)}, ${valueText(it.value)}" }
    Canvas(
        modifier
            .clearAndSetSemantics { contentDescription = listOf(title, spoken, table).filter { it.isNotEmpty() }.joinToString(". "); pickedText?.let { stateDescription = it } }
            .then(
                if (compact) Modifier else Modifier.pointerInput(points) {
                    awaitEachGesture {
                        val down = awaitFirstDown()
                        fun pick(x: Float) {
                            val sorted = trend.points
                            if (sorted.isNotEmpty()) selection = sorted[((x / (size.width - 40.dp.toPx())) * sorted.size).toInt().coerceIn(0, sorted.lastIndex)].dateMs
                        }
                        // A horizontal drag scrubs; a vertical one still scrolls the page.
                        val drag = awaitHorizontalTouchSlopOrCancellation(down.id) { change, _ -> change.consume(); pick(change.position.x) }
                        if (drag != null) horizontalDrag(drag.id) { it.consume(); pick(it.position.x) }
                        selection = null
                    }
                },
            ),
    ) {
        if (trend.points.isEmpty()) return@Canvas
        val right = if (compact) 0f else 40.dp.toPx()
        val bottom = if (compact) 0f else 18.dp.toPx() * fontScale
        val plot = Rect(0f, 4.dp.toPx(), size.width - right, size.height - bottom)
        val span = (trend.yMax - trend.yMin).takeIf { it > 0 } ?: 1.0
        fun y(v: Double) = (plot.bottom - (v - trend.yMin) / span * plot.height).toFloat()
        val slot = plot.width / trend.points.size
        fun x(i: Int) = plot.left + slot * (i + 0.5f)

        if (!compact) {
            niceTicks(trend.yMin, trend.yMax).forEach { v ->
                drawLine(d.grid, Offset(plot.left, y(v)), Offset(plot.right, y(v)), 0.5.dp.toPx())
                val label = measure.measure(compactNumber(v), axis)
                drawText(label, d.secondary, Offset(plot.right + 6.dp.toPx(), y(v) - label.size.height / 2f))
            }
            // About five dates, fewer when a large text size makes them touch.
            val widest = trend.points.maxOf { measure.measure(dateText(it.dateMs), axis).size.width } + 8.dp.toPx()
            val step = maxOf(ceil(trend.points.size / 5.0).toInt(), ceil(widest / slot).toInt(), 1)
            var free = 0f
            for (i in trend.points.indices step step) {
                val label = measure.measure(dateText(trend.points[i].dateMs), axis)
                val left = (x(i) - label.size.width / 2f).coerceIn(0f, (plot.right - label.size.width).coerceAtLeast(0f))
                if (left < free) continue
                drawText(label, d.secondary, Offset(left, plot.bottom + 4.dp.toPx()))
                free = left + label.size.width + 6.dp.toPx()
            }
        }
        trend.selected?.let { drawLine(d.secondary.copy(alpha = 0.35f), Offset(x(it.toInt()), plot.top), Offset(x(it.toInt()), plot.bottom), 1.dp.toPx()) }

        if (line) {
            if (trend.showsBand) trend.points.forEachIndexed { i, p ->
                val low = p.low; val high = p.high
                if (low != null && high != null) drawLine(colors.mark.copy(alpha = 0.22f), Offset(x(i), y(low)), Offset(x(i), y(high)), (if (trend.points.size > 60) 2 else 4).dp.toPx(), StrokeCap.Round)
            }
            val path = monotone(trend.points.mapIndexed { i, p -> Offset(x(i), y(p.value)) })
            val area = Path().apply { addPath(path); lineTo(x(trend.points.lastIndex), plot.bottom); lineTo(x(0), plot.bottom); close() }
            drawPath(area, Brush.verticalGradient(listOf(colors.mark.copy(alpha = if (dark) 0.3f else 0.22f), colors.mark.copy(alpha = 0f)), plot.top, plot.bottom))
            drawPath(path, colors.mark, style = Stroke((if (compact) 2f else 2.5f).dp.toPx(), cap = StrokeCap.Round, join = StrokeJoin.Round))
            trend.highlighted?.toInt()?.let {
                val r = (if (compact) 3.5f else 5f).dp.toPx()
                drawCircle(d.card, r + 2.dp.toPx(), Offset(x(it), y(trend.points[it].value)))
                drawCircle(colors.mark, r, Offset(x(it), y(trend.points[it].value)))
            }
        } else {
            val w = slot * if (compact) 0.66f else 0.6f
            val radius = CornerRadius((if (compact) 2 else 4).dp.toPx())
            trend.points.forEachIndexed { i, p ->
                val dimmed = trend.selected != null && trend.selected!!.toInt() != i
                val bar = Path().apply { addRoundRect(RoundRect(Rect(x(i) - w / 2, minOf(y(p.value), plot.bottom), x(i) + w / 2, plot.bottom), topLeft = radius, topRight = radius)) }
                drawPath(bar, colors.mark.copy(alpha = if (!dimmed) 1f else if (dark) 0.5f else 0.42f))
            }
        }
        trend.average?.let {
            dashed(d.secondary.copy(alpha = 0.7f), y(it), plot, 3.dp.toPx())
            if (!compact) {
                val label = measure.measure(average!!, strong)
                val at = chartAverageLabelSlot(trend.points, plot.width.toDouble(), label.size.width.toDouble())?.toInt() ?: 0
                tag(label, d.secondary, d.card, Offset(x(at) - label.size.width / 2f, y(it) - label.size.height - 3.dp.toPx()), plot)
            }
        }
        goal?.let {
            dashed(colors.ink.copy(alpha = 0.7f), y(it), plot, 1.dp.toPx())
            if (!compact) {
                val label = measure.measure(goalText!!, strong)
                tag(label, colors.ink, d.card, Offset(plot.right - label.size.width - 4.dp.toPx(), y(it) - label.size.height - 3.dp.toPx()), plot)
            }
        }
        if (picked != null && !compact) {
            val top = measure.measure(dateText(picked.dateMs), Type11Medium)
            val value = measure.measure(valueText(picked.value), calloutValue)
            val box = Size(maxOf(top.size.width, value.size.width) + 16.dp.toPx(), top.size.height + value.size.height + 9.dp.toPx())
            val left = (x(trend.selected!!.toInt()) - box.width / 2).coerceIn(plot.left, (plot.right - box.width).coerceAtLeast(plot.left))
            drawRoundRect(d.inset, Offset(left, plot.top), box, CornerRadius(8.dp.toPx()))
            drawText(top, d.secondary, Offset(left + 8.dp.toPx(), plot.top + 4.dp.toPx()))
            drawText(value, d.primary, Offset(left + 8.dp.toPx(), plot.top + 5.dp.toPx() + top.size.height))
        }
    }
}

private val Type11Medium = androidx.compose.ui.text.TextStyle(fontSize = androidx.compose.ui.unit.TextUnit(11f, androidx.compose.ui.unit.TextUnitType.Sp), fontWeight = FontWeight.Medium)

private fun DrawScope.dashed(color: Color, y: Float, plot: Rect, on: Float) = drawLine(
    color, Offset(plot.left, y), Offset(plot.right, y), 1.dp.toPx(), pathEffect = PathEffect.dashPathEffect(floatArrayOf(on, 3.dp.toPx())),
)

private fun DrawScope.tag(label: TextLayoutResult, ink: Color, ground: Color, at: Offset, plot: Rect) {
    val pad = 4.dp.toPx()
    val x = at.x.coerceIn(plot.left + pad, (plot.right - label.size.width - pad).coerceAtLeast(plot.left + pad))
    val y = at.y.coerceAtLeast(plot.top)
    drawRoundRect(ground.copy(alpha = 0.9f), Offset(x - pad, y), Size(label.size.width + 2 * pad, label.size.height.toFloat()), CornerRadius(label.size.height / 2f))
    drawText(label, ink, Offset(x, y))
}

/** Monotone cubic through the points: no overshoot between two days. */
private fun monotone(p: List<Offset>): Path {
    val path = Path()
    if (p.isEmpty()) return path
    path.moveTo(p[0].x, p[0].y)
    if (p.size == 1) return path
    val slopes = (0 until p.lastIndex).map { (p[it + 1].y - p[it].y) / (p[it + 1].x - p[it].x) }
    val tangent = p.indices.map { i ->
        when {
            i == 0 -> slopes.first()
            i == p.lastIndex -> slopes.last()
            slopes[i - 1] * slopes[i] <= 0 -> 0f
            else -> 2 * slopes[i - 1] * slopes[i] / (slopes[i - 1] + slopes[i])
        }
    }
    for (i in 0 until p.lastIndex) {
        val third = (p[i + 1].x - p[i].x) / 3
        path.cubicTo(p[i].x + third, p[i].y + tangent[i] * third, p[i + 1].x - third, p[i + 1].y - tangent[i + 1] * third, p[i + 1].x, p[i + 1].y)
    }
    return path
}

/** About four round values between two bounds. */
internal fun niceTicks(min: Double, max: Double): List<Double> {
    val raw = (max - min) / 4
    if (raw <= 0 || !raw.isFinite()) return emptyList()
    val base = 10.0.pow(floor(log10(raw)))
    val step = listOf(1.0, 2.0, 2.5, 5.0, 10.0).first { it * base >= raw } * base
    return generateSequence(ceil(min / step) * step) { it + step }.takeWhile { it <= max + step * 1e-6 }.toList()
}

/** "1.2K": one to three significant digits. */
internal fun compactNumber(v: Double): String {
    val (scaled, suffix) = when {
        abs(v) >= 1e9 -> v / 1e9 to "B"
        abs(v) >= 1e6 -> v / 1e6 to "M"
        abs(v) >= 1e3 -> v / 1e3 to "K"
        else -> v to ""
    }
    val digits = if (abs(scaled) >= 100 || scaled % 1.0 == 0.0) 0 else 1
    return "%.${digits}f$suffix".format(scaled)
}

private fun shortDay(ms: Long): String =
    Instant.ofEpochMilli(ms).atZone(ZoneId.systemDefault()).format(DateTimeFormatter.ofPattern("MMM d", Locale.getDefault()))
