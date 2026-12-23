package app.fondation.android.ui.theme

import androidx.compose.runtime.Immutable
import androidx.compose.ui.graphics.Color
import uniffi.fondation_client_core.ChartHue
import uniffi.fondation_client_core.ChartHueColors
import uniffi.fondation_client_core.ChartThemeColors
import uniffi.fondation_client_core.ThemeColors
import uniffi.fondation_client_core.chartAccentColors
import uniffi.fondation_client_core.chartHueColors
import uniffi.fondation_client_core.chartSurface

/** A category of the data pages. Amber is not one: it means "Needs you". */
enum class DataHue(internal val core: ChartHue?) {
    Orange(ChartHue.ORANGE), Red(ChartHue.RED), Teal(ChartHue.TEAL), Purple(ChartHue.PURPLE), Mint(ChartHue.MINT),
    Green(ChartHue.GREEN), Blue(ChartHue.BLUE), Indigo(ChartHue.INDIGO), Graphite(ChartHue.GRAPHITE), Accent(null),
}

@Immutable
data class HueColors(
    /** Bars, lines, rings. */
    val mark: Color,
    /** Text and icons. */
    val ink: Color,
    val wash: Color,
    val track: Color,
    /** Where the sweep of a ring starts; it ends on [mark]. */
    val sweepStart: Color,
)

/** Surfaces, text roles and hues of the data pages (`DataSurface`, `DataPalette`). */
@Immutable
data class DataColors(
    val page: Color,
    val card: Color,
    val inset: Color,
    val primary: Color,
    val secondary: Color,
    val tertiary: Color,
    val hairline: Color,
    val grid: Color,
    val separator: Color,
    private val hues: Map<DataHue, HueColors>,
) {
    fun hue(hue: DataHue): HueColors = hues.getValue(hue)
}

private fun ChartHueColors.toHue() = HueColors(
    mark = rgb(mark), ink = rgb(ink),
    wash = rgb(mark, washAlpha.toFloat()), track = rgb(mark, trackAlpha.toFloat()), sweepStart = rgb(sweepStart),
)

fun dataColors(core: ThemeColors, dark: Boolean): DataColors {
    val theme = core.palette?.let { ChartThemeColors(it.canvas, it.groupedCard, it.sidebar, it.cardBg, it.textStrong, it.fgMuted) }
    val s = chartSurface(theme, dark, desktop = false)
    return DataColors(
        page = rgb(s.page), card = rgb(s.card), inset = rgb(s.inset),
        primary = rgb(s.primary), secondary = rgb(s.secondary), tertiary = rgb(s.tertiary),
        hairline = rgb(s.line, s.hairlineAlpha.toFloat()),
        grid = rgb(s.line, s.gridAlpha.toFloat()),
        separator = rgb(s.line, s.separatorAlpha.toFloat()),
        hues = DataHue.entries.associateWith { hue ->
            (hue.core?.let { chartHueColors(it, dark) } ?: chartAccentColors(core.accent, core.accent, dark)).toHue()
        },
    )
}
