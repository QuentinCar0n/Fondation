package app.fondation.android.ui.theme

import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.PlatformTextStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp

enum class FontDesign { Default, Rounded, Serif, Monospaced }

/** Text settings applied at the root (Settings > Appearance), and the styles of the theme. */
@Immutable
data class TextSettings(
    /** Font setting: `system`, `rounded` or `serif`. */
    val design: String = "system",
    /** Fixed size of code, null when it follows the text. */
    val codeSize: Float? = null,
    val renderMath: Boolean = true,
    /** Scale of the replies of the agent (Text size / 16). */
    val replyScale: Float = 1f,
    /** Claude theme: headings in serif, semibold. */
    val serifHeadings: Boolean = false,
    /** Codex theme: statuses and short values in monospace. */
    val monoStatus: Boolean = false,
)

val LocalTextSettings = staticCompositionLocalOf { TextSettings() }

// Android has no rounded system family: the rounded design is the system font (README, decisions).
private fun family(design: FontDesign, settings: TextSettings): FontFamily = when (design) {
    FontDesign.Monospaced -> FontFamily.Monospace
    FontDesign.Serif -> FontFamily.Serif
    FontDesign.Rounded -> FontFamily.Default
    FontDesign.Default -> if (settings.design == "serif") FontFamily.Serif else FontFamily.Default
}

private val Trim = PlatformTextStyle(includeFontPadding = false)

object Type {
    /**
     * The fixed sizes of the app (`Font.scaled`): [size] at the default text size, and between 0.9
     * and 1.4 times [size] at the others, which the rows of fixed height still hold.
     */
    @Composable
    @ReadOnlyComposable
    fun scaled(
        size: Number,
        weight: FontWeight = FontWeight.Normal,
        design: FontDesign = FontDesign.Default,
        tracking: TextUnit = 0.em,
    ): TextStyle {
        val density = LocalDensity.current
        val fixed = size.toFloat() * density.fontScale.coerceIn(0.9f, 1.4f)
        // Through dp: from Android 14 on, one sp of a large font scale depends on the size.
        return style(with(density) { fixed.dp.toSp() }, weight, design, tracking)
    }

    /** Text that follows the text size of the user without a limit (the text styles of iOS). */
    @Composable
    @ReadOnlyComposable
    fun dynamic(size: Number, weight: FontWeight = FontWeight.Normal, design: FontDesign = FontDesign.Default): TextStyle =
        style(size.toFloat().sp, weight, design, 0.em)

    /** Titles of pages: serif in the Claude theme. */
    @Composable
    @ReadOnlyComposable
    fun heading(size: Number, weight: FontWeight = FontWeight.SemiBold): TextStyle =
        if (LocalTextSettings.current.serifHeadings) scaled(size, FontWeight.SemiBold, FontDesign.Serif) else scaled(size, weight)

    /** Statuses and short values: monospaced in the Codex theme. */
    @Composable
    @ReadOnlyComposable
    fun status(size: Number, weight: FontWeight = FontWeight.Normal): TextStyle =
        scaled(size, weight, if (LocalTextSettings.current.monoStatus) FontDesign.Monospaced else FontDesign.Default)

    @Composable
    @ReadOnlyComposable
    private fun style(size: TextUnit, weight: FontWeight, design: FontDesign, tracking: TextUnit) = TextStyle(
        fontSize = size,
        lineHeight = 1.25.em,
        fontWeight = weight,
        fontFamily = family(design, LocalTextSettings.current),
        letterSpacing = tracking,
        platformStyle = Trim,
    )
}

/** Digits of one width, for times and counts. */
fun TextStyle.tabular(): TextStyle = copy(fontFeatureSettings = "tnum")

/** Text roles of the data pages (`DataType`): Health, bots, usage. */
object DataType {
    val hero: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(34, FontWeight.Bold, FontDesign.Rounded).tabular()
    val number: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(22, FontWeight.SemiBold, FontDesign.Rounded).tabular()
    val smallNumber: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(17, FontWeight.SemiBold, FontDesign.Rounded).tabular()
    val unit: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(15, FontWeight.SemiBold, FontDesign.Rounded)
    val cardTitle: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(15, FontWeight.SemiBold)
    val sentence: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(20, FontWeight.SemiBold)
    val section: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(20, FontWeight.Bold)
    val caption: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(13).tabular()
    val captionStrong: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(13, FontWeight.SemiBold).tabular()
    val caption2: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(11).tabular()
    val headline: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(17, FontWeight.SemiBold)
    val subheadline: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(15)
    val body: TextStyle @Composable @ReadOnlyComposable get() = Type.dynamic(17)
    val pageTitle: TextStyle
        @Composable @ReadOnlyComposable get() =
            if (LocalTextSettings.current.serifHeadings) Type.dynamic(34, FontWeight.SemiBold, FontDesign.Serif)
            else Type.dynamic(34, FontWeight.Bold)
}
