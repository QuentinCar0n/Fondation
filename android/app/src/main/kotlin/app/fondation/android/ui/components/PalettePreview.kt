package app.fondation.android.ui.components

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.mix
import app.fondation.android.ui.theme.rgb
import uniffi.fondation_client_core.AccentPalette

/** A small drawing of the app in a palette, light and dark side by side. Silent for TalkBack. */
@Composable
fun PalettePreview(palette: AccentPalette, modifier: Modifier = Modifier) {
    val shape = RoundedCornerShape(10.dp)
    Canvas(modifier.fillMaxWidth().height(72.dp).clip(shape).border(1.dp, Fondation.colors.overlay.copy(alpha = 0.08f), shape).clearAndSetSemantics {}) {
        miniWindow(palette.light, dark = false, left = 0f)
        miniWindow(palette.dark, dark = true, left = size.width / 2)
    }
}

private fun DrawScope.miniWindow(accent: UInt, dark: Boolean, left: Float) {
    fun pick(light: Long, darkValue: Long) = rgb(if (dark) darkValue else light)
    fun bar(x: Float, y: Float, w: Float, h: Float, color: Color, radius: Float = h / 2) =
        drawRoundRect(color, Offset(left + x, y), Size(w, h), CornerRadius(radius))
    val u = 1.dp.toPx()
    val width = size.width / 2
    val side = maxOf(18 * u, width * 0.27f)
    val line = pick(0xDCDCE0, 0x3A3A3E)
    val soft = pick(0xE9E9EC, 0x2A2A2E)
    val ink = rgb(accent)
    drawRect(pick(0xFFFFFF, 0x0E0E10), Offset(left, 0f), Size(width, size.height))
    drawRect(pick(0xF5F5F6, 0x161618), Offset(left, 0f), Size(side, size.height))
    drawRect(pick(0xE2E2E6, 0x2C2C30), Offset(left + side - u, 0f), Size(u, size.height))
    bar(4 * u, 8 * u, side * 0.45f, 3 * u, soft)
    repeat(3) { i ->
        val y = (17 + i * 13) * u
        val on = i == 1
        if (on) bar(4 * u, y, side - 8 * u, 9 * u, if (dark) mix(0x161618, accent, 0.24) else mix(0xFFFFFF, accent, 0.14), 3 * u)
        bar(7 * u, y + 3 * u, 3 * u, 3 * u, if (on) ink else line)
        bar(13 * u, y + 3.25f * u, (side - 8 * u) * 0.62f - 3 * u, 2.5f * u, if (on) pick(0x2A2A2E, 0xE6E6EA) else line)
    }
    val x = side + 6 * u
    val room = width - side - 12 * u
    val bubble = room * 0.46f
    bar(x + room - bubble, 8 * u, bubble, 10 * u, if (dark) mix(0x1E1E21, accent, 0.10) else mix(0xF1F1F3, accent, 0.07), 4 * u)
    bar(x, 24 * u, room * 0.7f, 3 * u, line)
    bar(x, 31 * u, room * 0.52f, 3 * u, line)
    bar(x, 38 * u, room * 0.3f, 3 * u, ink)
    // Composer with its send button.
    val top = size.height - 20 * u
    bar(x, top, room, 14 * u, pick(0xE2E2E6, 0x2C2C30), 7 * u)
    bar(x + u, top + u, room - 2 * u, 12 * u, pick(0xFFFFFF, 0x161618), 6 * u)
    drawCircle(ink, 4.5f * u, Offset(left + x + room - 7 * u, top + 7 * u))
}
