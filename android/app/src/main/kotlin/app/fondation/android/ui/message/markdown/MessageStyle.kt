package app.fondation.android.ui.message.markdown

import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.remember
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.PlatformTextStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.LineHeightStyle
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalTextSettings
import app.fondation.android.ui.theme.rgb
import kotlin.math.roundToInt

/** Colors of the text of a message, the same in every theme (`MarkdownSelectableTextIOS`, `FondationPalette`). */
@Immutable
class MessageColors(dark: Boolean) {
    private fun gray(light: Float, darkValue: Float, dark: Boolean) = if (dark) Color(darkValue, darkValue, darkValue) else Color(light, light, light)

    val text = gray(0.1f, 0.886f, dark)
    val codeText = gray(0.15f, 0.86f, dark)
    val codeFill = gray(0.925f, 0.16f, dark)
    val codeBox = gray(0.96f, 0.06f, dark)
    /** Thin lines and faint fills: the ink with an alpha. */
    val ink = if (dark) Color.White else Color.Black
    val bubble = gray(0.945f, 0.125f, dark)
    val foldedBubble = gray(0.94f, 0.118f, dark)
    val bubbleText = gray(0.1f, 0.89f, dark)

    companion object {
        val link = rgb(0x5EA0F7)
        val done = rgb(0x45C983)
        val failed = rgb(0xE55A5E)
        val amber = rgb(0xE8AD4A)
        val guest = rgb(0xD945F0)
        val skill = rgb(0x346BF1)
        private val light = MessageColors(false)
        private val darkOnes = MessageColors(true)
        val current: MessageColors @Composable @ReadOnlyComposable get() = if (Fondation.colors.dark) darkOnes else light
    }
}

/** Sizes of a reply: 17 points, times the text size of the phone and the Text size of Appearance, to a whole point. */
@Immutable
data class MessageStyle(val size: Int, val codeSize: Float, val text: TextStyle, val mono: FontFamily, val fontScale: Float) {
    /** A size of this message, already scaled: through dp, so that no other scale applies. */
    @Composable
    @ReadOnlyComposable
    fun units(points: Float): TextUnit = with(LocalDensity.current) { points.dp.toSp() }
}

private val Tight = LineHeightStyle(LineHeightStyle.Alignment.Proportional, LineHeightStyle.Trim.Both)
/** The natural line of the system font, then 0.43 em between two lines. */
private val ReplyLine = 1.62.em

@Composable
fun rememberMessageStyle(points: Float = 17f): MessageStyle {
    val settings = LocalTextSettings.current
    val density = LocalDensity.current
    val color = MessageColors.current.text
    return remember(points, settings, density, color) {
        val size = (points * settings.replyScale * density.fontScale).roundToInt()
        MessageStyle(
            size = size,
            codeSize = settings.codeSize?.let { it * density.fontScale } ?: (size * 0.82f).roundToInt().toFloat(),
            text = TextStyle(
                fontSize = with(density) { size.dp.toSp() }, lineHeight = ReplyLine, color = color,
                fontFamily = if (settings.design == "serif") FontFamily.Serif else FontFamily.Default,
                platformStyle = PlatformTextStyle(includeFontPadding = false), lineHeightStyle = Tight,
            ),
            mono = FontFamily.Monospace, fontScale = density.fontScale,
        )
    }
}

/** Weights of the blocks. */
internal val HeadingWeight = FontWeight.SemiBold
