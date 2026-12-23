package app.fondation.android.ui.data

import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.DataHue
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Shapes
import java.text.DecimalFormatSymbols
import java.util.Locale
import uniffi.fondation_client_core.ChartDelta
import uniffi.fondation_client_core.ChartDeltaDirection
import uniffi.fondation_client_core.ChartNumberLocale
import uniffi.fondation_client_core.ChartValuePart
import uniffi.fondation_client_core.chartComparisonFractions
import uniffi.fondation_client_core.chartSpokenValue

/** Number format of the phone, for the value texts of the core. */
fun chartLocale(locale: Locale = Locale.getDefault()): ChartNumberLocale {
    val s = DecimalFormatSymbols.getInstance(locale)
    val grouping = (java.text.NumberFormat.getIntegerInstance(locale) as? java.text.DecimalFormat)
    val indian = locale.country in setOf("IN", "BD", "NP", "PK")
    return ChartNumberLocale(
        decimalSeparator = "${s.decimalSeparator}", groupingSeparator = "${s.groupingSeparator}", minusSign = "${s.minusSign}",
        minimumGroupingDigits = (if (locale.language in setOf("es", "pl", "pt", "it")) 2 else 1).toUByte(),
        secondaryGroup = (if (indian) 2 else grouping?.groupingSize ?: 3).toUByte(),
    )
}

/** Text sizes from which the headers stack (accessibility sizes of iOS). */
@Composable
internal fun largeText(): Boolean = LocalDensity.current.fontScale >= 1.5f

/** Card of a data page: solid, a hairline, no shadow. With [onClick] the whole card is a button. */
@Composable
fun DataCard(
    modifier: Modifier = Modifier,
    title: String? = null,
    symbol: Sym? = null,
    hue: DataHue = DataHue.Graphite,
    timestamp: String? = null,
    onClick: (() -> Unit)? = null,
    content: @Composable ColumnScope.() -> Unit,
) {
    val d = Fondation.data
    Column(
        modifier.fillMaxWidth()
            .then(onClick?.let { Modifier.pressable(it, pressedScale = 0.985f, pressedAlpha = 0.94f).semantics(mergeDescendants = true) {} } ?: Modifier)
            .background(d.card, Shapes.dataCard).border(Dimens.hairline, d.hairline, Shapes.dataCard).padding(Dimens.dataCardPadding),
        Arrangement.spacedBy(12.dp),
    ) {
        if (title != null || timestamp != null || onClick != null) CardHeader(title, symbol, hue, timestamp, onClick != null)
        content()
    }
}

@Composable
private fun CardHeader(title: String?, symbol: Sym?, hue: DataHue, timestamp: String?, chevron: Boolean) {
    val d = Fondation.data
    val ink = d.hue(hue).ink
    val stacked = largeText()
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            symbol?.let { Symbol(it, 15, tint = ink) }
            Text(
                title.orEmpty(), Modifier.weight(1f).semantics { heading() }, style = DataType.cardTitle, color = ink,
                maxLines = if (stacked) 3 else 1, overflow = TextOverflow.Ellipsis,
            )
            if (!stacked) timestamp?.let { Text(it, style = DataType.caption, color = d.secondary, maxLines = 1) }
            if (chevron) Symbol(Sym.Forward, 13, tint = d.tertiary)
        }
        if (stacked) timestamp?.let { Text(it, style = DataType.caption, color = d.secondary) }
    }
}

/** Well inside a data card. */
@Composable
fun Modifier.dataInset(): Modifier = background(Fondation.data.inset, Shapes.dataInset)

@Composable
fun DataEmptyState(
    symbol: Sym,
    title: String,
    message: String,
    modifier: Modifier = Modifier,
    hue: DataHue = DataHue.Graphite,
    action: String? = null,
    onAction: () -> Unit = {},
) {
    val d = Fondation.data
    val h = d.hue(hue)
    Column(
        modifier.fillMaxWidth().padding(vertical = 28.dp, horizontal = 20.dp),
        Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally,
    ) {
        Box(Modifier.size(56.dp).background(h.wash, CircleShape), Alignment.Center) { Symbol(symbol, 22, tint = h.ink) }
        Column(verticalArrangement = Arrangement.spacedBy(4.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            Text(title, style = DataType.headline, color = d.primary, textAlign = TextAlign.Center)
            Text(message, style = DataType.subheadline, color = d.secondary, textAlign = TextAlign.Center)
        }
        action?.let {
            Box(
                Modifier.padding(top = 4.dp).pressable(onAction, pressedScale = 0.985f).background(d.hue(DataHue.Accent).mark, CircleShape)
                    .heightIn(min = Dimens.target).padding(horizontal = 16.dp),
                Alignment.Center,
            ) { Text(it, style = DataType.cardTitle, color = Fondation.colors.panel.onAccent) }
        }
    }
}

@Composable
fun DataErrorState(message: String, modifier: Modifier = Modifier, onRetry: (() -> Unit)? = null) {
    val d = Fondation.data
    Row(
        modifier.fillMaxWidth().background(d.card, Shapes.dataCard).border(Dimens.hairline, d.hairline, Shapes.dataCard)
            .heightIn(min = 52.dp).padding(horizontal = 16.dp, vertical = 8.dp),
        Arrangement.spacedBy(10.dp), Alignment.CenterVertically,
    ) {
        Symbol(Sym.Warning, 15, tint = d.secondary)
        Text(message, Modifier.weight(1f), style = DataType.subheadline, color = d.primary)
        onRetry?.let { LinkButton(stringResource(R.string.retry), it, color = d.hue(DataHue.Accent).ink) }
    }
}

/** Title above a group of cards, with an optional line and an optional action ("Show All"). */
@Composable
fun SectionHeader(title: String, modifier: Modifier = Modifier, subtitle: String? = null, action: String? = null, onAction: () -> Unit = {}) {
    val d = Fondation.data
    Row(modifier.fillMaxWidth().padding(horizontal = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
            Text(title, Modifier.semantics { heading() }, style = DataType.section, color = d.primary)
            subtitle?.let { Text(it, style = DataType.caption, color = d.secondary) }
        }
        action?.let { LinkButton(it, onAction, color = d.hue(DataHue.Accent).ink) }
    }
}

/** One line that does not fit its width is drawn smaller, down to 0.7 (`minimumScaleFactor`). */
private fun Modifier.shrinkToFit(): Modifier = layout { measurable, constraints ->
    val line = measurable.measure(constraints.copy(minWidth = 0, maxWidth = Constraints.Infinity))
    val scale = if (constraints.hasBoundedWidth && line.width > constraints.maxWidth) maxOf(0.7f, constraints.maxWidth / line.width.toFloat()) else 1f
    val width = (line.width * scale).toInt().coerceIn(constraints.minWidth, constraints.maxWidth)
    val height = (line.height * scale).toInt()
    layout(width, height) {
        line.placeWithLayer(0, 0) { scaleX = scale; scaleY = scale; transformOrigin = TransformOrigin(0f, 0f) }
    }
}

/** A value and its units. The number counts up once when it appears. */
@Composable
fun CountingValue(
    value: Double,
    format: (Double) -> List<ChartValuePart>,
    modifier: Modifier = Modifier,
    number: TextStyle = DataType.number,
    unit: TextStyle = DataType.unit,
) {
    val d = Fondation.data
    val motion = LocalMotion.current
    val shown = remember { Animatable(if (motion.reduced) 1f else 0f) }
    LaunchedEffect(Unit) { shown.animateTo(1f, motion.count()) }
    val spoken = chartSpokenValue(format(value))
    Row(modifier.clearAndSetSemantics { contentDescription = spoken }.shrinkToFit(), Arrangement.spacedBy(3.dp)) {
        val parts = format(if (shown.value == 1f) value else value * shown.value)
        parts.forEachIndexed { i, part ->
            Text(part.number, Modifier.alignByBaseline(), style = number, color = d.primary, maxLines = 1, softWrap = false)
            part.unit?.let {
                Text(it, Modifier.alignByBaseline().padding(end = if (i < parts.lastIndex) 3.dp else 0.dp), style = unit, color = d.secondary, maxLines = 1)
            }
        }
    }
}

/** Change against the usual level: an arrow and a percent, never the color alone. */
@Composable
fun DeltaLabel(delta: ChartDelta, modifier: Modifier = Modifier, hue: DataHue? = null) {
    val d = Fondation.data
    val ink = hue?.let { d.hue(it).ink } ?: d.secondary
    val symbol = when (delta.direction) {
        ChartDeltaDirection.UP -> Sym.TrendUp
        ChartDeltaDirection.DOWN -> Sym.TrendDown
        ChartDeltaDirection.FLAT -> Sym.TrendFlat
    }
    Row(modifier.clearAndSetSemantics { contentDescription = delta.spoken }, Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
        Symbol(symbol, 11, tint = ink)
        Text(delta.title, style = DataType.captionStrong, color = ink, maxLines = 1)
        delta.subtitle?.let { Text(it, style = DataType.caption, color = d.secondary, maxLines = 1) }
    }
}

enum class MetricSize { Hero, Regular, Compact }

/** A label, a big value, and under it the change or a line of text. */
@Composable
fun MetricTile(
    value: Double?,
    format: (Double) -> List<ChartValuePart>,
    modifier: Modifier = Modifier,
    label: String? = null,
    size: MetricSize = MetricSize.Regular,
    delta: ChartDelta? = null,
    caption: String? = null,
    empty: String = stringResource(R.string.data_no_data),
    hue: DataHue? = null,
) {
    val d = Fondation.data
    val compact = size == MetricSize.Compact
    Column(modifier.fillMaxWidth().semantics(mergeDescendants = true) {}, Arrangement.spacedBy(if (compact) 2.dp else 4.dp)) {
        label?.let { Text(it, style = DataType.caption, color = d.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis) }
        if (value == null) {
            Text(empty, style = if (compact) DataType.caption else DataType.body, color = d.secondary)
        } else {
            val number = when (size) {
                MetricSize.Hero -> DataType.hero
                MetricSize.Regular -> DataType.number
                MetricSize.Compact -> DataType.smallNumber
            }
            CountingValue(value, format, number = number, unit = if (compact) DataType.caption else DataType.unit)
        }
        if (delta != null && value != null) DeltaLabel(delta, hue = hue)
        else caption?.let { Text(it, style = DataType.caption, color = d.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis) }
    }
}

/** Today against the usual level, for [HighlightCard]. */
data class Comparison(val current: Double, val currentText: String, val currentLabel: String, val usual: Double, val usualText: String, val usualLabel: String)

/** A data card that says one thing in a sentence, with an optional comparison or trend. */
@Composable
fun HighlightCard(
    title: String,
    sentence: String,
    modifier: Modifier = Modifier,
    symbol: Sym? = null,
    hue: DataHue = DataHue.Accent,
    onClick: (() -> Unit)? = null,
    comparison: Comparison? = null,
    trend: List<Double>? = null,
) {
    DataCard(modifier, title, symbol, hue, onClick = onClick) {
        Text(sentence, style = DataType.sentence, color = Fondation.data.primary)
        comparison?.let { ComparisonBars(it, hue, Modifier.padding(top = 2.dp)) }
        trend?.let { Sparkline(it, Modifier.fillMaxWidth().height(44.dp).padding(top = 2.dp), hue) }
    }
}

@Composable
private fun ComparisonBars(c: Comparison, hue: DataHue, modifier: Modifier = Modifier) {
    val colors = Fondation.colors
    val d = Fondation.data
    val motion = LocalMotion.current
    val filled = remember { Animatable(if (motion.reduced) 1f else 0f) }
    LaunchedEffect(Unit) { kotlinx.coroutines.delay(100); filled.animateTo(1f, motion.fill()) }
    val share = chartComparisonFractions(c.current, c.usual)
    val spoken = "${c.currentLabel} ${c.currentText}, ${c.usualLabel} ${c.usualText}"
    Column(modifier.fillMaxWidth().clearAndSetSemantics { contentDescription = spoken }, Arrangement.spacedBy(10.dp)) {
        listOf(
            Bar(c.currentText, c.currentLabel, share.current, d.hue(hue).ink, d.hue(hue).mark),
            Bar(c.usualText, c.usualLabel, share.usual, d.primary, d.hue(DataHue.Graphite).mark.copy(alpha = if (colors.dark) 0.5f else 0.4f)),
        ).forEach { bar ->
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                if (largeText()) {
                    Text(bar.value, style = DataType.smallNumber, color = bar.ink)
                    Text(bar.label, style = DataType.caption, color = d.secondary)
                } else Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(bar.value, Modifier.alignByBaseline(), style = DataType.smallNumber, color = bar.ink)
                    Text(bar.label, Modifier.alignByBaseline(), style = DataType.caption, color = d.secondary)
                }
                Box(
                    // Never thinner than its own height.
                    Modifier.fillMaxWidth((bar.fraction * filled.value).toFloat().coerceIn(0.025f, 1f)).height(8.dp).background(bar.fill, CircleShape),
                )
            }
        }
    }
}

private data class Bar(
    val value: String, val label: String, val fraction: Double,
    val ink: androidx.compose.ui.graphics.Color, val fill: androidx.compose.ui.graphics.Color,
)
