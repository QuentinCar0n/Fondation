package app.fondation.android.ui.data

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.DataHue
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import java.time.Instant
import java.time.ZoneId
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit
import uniffi.fondation_client_core.chartTimeColumnWidth

/** One event of a vertical timeline: time, rail with a dot or a symbol, title and detail. */
@Composable
fun TimelineEvent(
    time: String,
    title: String,
    modifier: Modifier = Modifier,
    detail: String? = null,
    hue: DataHue = DataHue.Graphite,
    symbol: Sym? = null,
    first: Boolean = false,
    last: Boolean = false,
    trailing: (@Composable () -> Unit)? = null,
) {
    val d = Fondation.data
    val h = d.hue(hue)
    val twelveHour = !android.text.format.DateFormat.is24HourFormat(LocalContext.current)
    val column = (chartTimeColumnWidth(time, twelveHour) * LocalDensity.current.fontScale).dp
    Row(modifier.fillMaxWidth().height(IntrinsicSize.Min).semantics(mergeDescendants = true) {}, Arrangement.spacedBy(12.dp)) {
        Text(time, Modifier.width(column).padding(top = 2.dp), style = DataType.caption, color = d.secondary, maxLines = 1, textAlign = TextAlign.End)
        Column(Modifier.width(22.dp).fillMaxHeight(), horizontalAlignment = Alignment.CenterHorizontally) {
            Box(Modifier.size(2.dp, 4.dp).background(if (first) Color.Transparent else d.separator))
            Box(Modifier.size(if (symbol == null) 14.dp else 22.dp).background(h.wash, CircleShape), Alignment.Center) {
                if (symbol == null) Box(Modifier.size(8.dp).background(h.mark, CircleShape)) else Symbol(symbol, 10, tint = h.ink)
            }
            Box(Modifier.width(2.dp).weight(1f).background(if (last) Color.Transparent else d.separator))
        }
        Column(Modifier.weight(1f).padding(bottom = if (last) 0.dp else 16.dp), Arrangement.spacedBy(2.dp)) {
            Text(title, style = DataType.cardTitle, color = d.primary)
            detail?.let { Text(it, style = DataType.caption, color = d.secondary) }
        }
        trailing?.invoke()
    }
}

data class DaySpan(val startMs: Long, val endMs: Long, val label: String, val hue: DataHue, val lane: Int = 0)

/** Where a span is drawn in the window, as fractions. Null outside of it. */
internal fun spanFrame(span: DaySpan, from: Long, to: Long): Pair<Float, Float>? {
    val start = maxOf(span.startMs, from)
    val end = minOf(span.endMs, to)
    if (to <= from || end <= start) return null
    val total = (to - from).toFloat()
    return (start - from) / total to (end - start) / total
}

/** The full hours of the window whose hour of the day is a multiple of [step]. */
internal fun hourTicks(from: Long, to: Long, step: Int, zone: ZoneId): List<ZonedDateTime> {
    val start = Instant.ofEpochMilli(from).atZone(zone)
    val floor = start.truncatedTo(ChronoUnit.HOURS)
    return generateSequence(if (floor < start) floor.plusHours(1) else floor) { it.plusHours(1) }
        .takeWhile { it.toInstant().toEpochMilli() <= to }.filter { it.hour % step == 0 }.toList()
}

/** A night or a day as a band: spans in lanes, hours below. */
@Composable
fun DayTimeline(
    spans: List<DaySpan>,
    from: Long,
    to: Long,
    modifier: Modifier = Modifier,
    lanes: List<String> = emptyList(),
    tickStep: Int = 3,
    laneHeight: Dp = 14.dp,
) {
    val d = Fondation.data
    val zone = ZoneId.systemDefault()
    val twelveHour = !android.text.format.DateFormat.is24HourFormat(LocalContext.current)
    val hour = DateTimeFormatter.ofPattern(if (twelveHour) "h a" else "HH")
    val time = DateTimeFormatter.ofPattern(if (twelveHour) "h:mm a" else "HH:mm")
    fun at(ms: Long) = Instant.ofEpochMilli(ms).atZone(zone).format(time)
    val spoken = spans.map { stringResource(R.string.data_span, it.label, at(it.startMs), at(it.endMs)) }.joinToString(". ")
    val count = maxOf(lanes.size, (spans.maxOfOrNull { it.lane } ?: 0) + 1)
    val colors = spans.map { d.hue(it.hue).mark }
    val measure = rememberTextMeasurer()
    val style = DataType.caption2
    Row(modifier.fillMaxWidth().clearAndSetSemantics { contentDescription = spoken }, Arrangement.spacedBy(8.dp)) {
        if (lanes.size > 1) Column(verticalArrangement = Arrangement.spacedBy(4.dp), horizontalAlignment = Alignment.End) {
            lanes.forEach { Box(Modifier.height(laneHeight), Alignment.Center) { Text(it, style = Type.scaled(11, FontWeight.Medium), color = d.secondary, maxLines = 1) } }
        }
        Column(Modifier.weight(1f), Arrangement.spacedBy(6.dp)) {
            Canvas(Modifier.fillMaxWidth().height((laneHeight + 4.dp) * count - 4.dp)) {
                val h = laneHeight.toPx()
                val step = h + 4.dp.toPx()
                val radius = CornerRadius(h / 3)
                repeat(count) { drawRoundRect(d.inset, Offset(0f, it * step), Size(size.width, h), radius) }
                spans.forEachIndexed { i, s ->
                    val (x, w) = spanFrame(s, from, to) ?: return@forEachIndexed
                    drawRoundRect(colors[i], Offset(x * size.width, s.lane * step), Size(maxOf(2.dp.toPx(), w * size.width), h), radius)
                }
            }
            Canvas(Modifier.fillMaxWidth().height(14.dp * LocalDensity.current.fontScale)) {
                hourTicks(from, to, tickStep, zone).forEach { t ->
                    val label = measure.measure(t.format(hour), style)
                    val x = (t.toInstant().toEpochMilli() - from).toFloat() / (to - from) * size.width
                    drawText(label, d.secondary, Offset((x - label.size.width / 2f).coerceIn(0f, (size.width - label.size.width).coerceAtLeast(0f)), 0f))
                }
            }
        }
    }
}
