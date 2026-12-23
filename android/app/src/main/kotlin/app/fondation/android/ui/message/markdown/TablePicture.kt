package app.fondation.android.ui.message.markdown

import android.graphics.Bitmap
import androidx.compose.runtime.Composable
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Canvas
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.drawscope.CanvasDrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalFontFamilyResolver
import androidx.compose.ui.text.TextMeasurer
import androidx.compose.ui.text.drawText
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.LayoutDirection
import app.fondation.android.ui.theme.Fondation
import kotlin.math.ceil
import uniffi.fondation_client_core.MarkdownTable
import uniffi.fondation_client_core.markdownTableWidths

private const val SCALE = 2f
private const val WIDTH = 1600.0

/** "Copy as PNG": the whole table, at most 1600 points wide, at scale 2, on the page color. */
@Composable
internal fun rememberTablePicture(table: MarkdownTable, style: MessageStyle): () -> Bitmap {
    val cells = rememberTableCells(table, style)
    val resolver = LocalFontFamilyResolver.current
    val dark = Fondation.colors.dark
    val line = Fondation.colors.panel.hairline
    val divider = Fondation.colors.panel.divider
    return {
        // The sizes of the text already hold the text scale of the phone.
        val density = Density(SCALE, style.fontScale)
        val measurer = TextMeasurer(resolver, density, LayoutDirection.Ltr, 0)
        val columns = table.columns.indices
        val natural = columns.map { c -> cells.rows.indices.maxOf { r -> cells.rows[r].getOrNull(c)?.let { measurer.measure(it, cells.style(r, c), softWrap = false).size.width } ?: 0 } / SCALE.toDouble() }
        val widths = markdownTableWidths(natural, table.columns.map { it.compressible }, WIDTH).widths.map { (it * SCALE).toFloat() }
        val padH = 10 * SCALE
        val padV = 8 * SCALE
        val laid = cells.rows.mapIndexed { r, row ->
            row.mapIndexed { c, text -> measurer.measure(text, cells.style(r, c), constraints = Constraints.fixedWidth((widths[c] - 2 * padH).toInt().coerceAtLeast(1))) }
        }
        val heights = laid.map { row -> (row.maxOfOrNull { it.size.height } ?: 0) + 2 * padV }
        val size = Size(widths.sum() + 2 * SCALE, heights.sum() + 2 * SCALE)
        val bitmap = ImageBitmap(ceil(size.width).toInt(), ceil(size.height).toInt())
        CanvasDrawScope().draw(density, LayoutDirection.Ltr, Canvas(bitmap), size) {
            drawRect(if (dark) Color.Black else Color.White)
            var y = SCALE
            laid.forEachIndexed { r, row ->
                var x = SCALE
                row.forEachIndexed { c, text -> drawText(text, topLeft = Offset(x + padH, y + padV)); x += widths[c] }
                y += heights[r]
                if (r < laid.lastIndex) {
                    val inset = if (r == 0) 0f else padH
                    drawLine(if (r == 0) line else divider, Offset(SCALE + inset, y), Offset(size.width - SCALE - inset, y), SCALE)
                }
            }
            drawRoundRect(line, Offset(SCALE / 2, SCALE / 2), Size(size.width - SCALE, size.height - SCALE), CornerRadius(12 * SCALE), Stroke(SCALE / 2))
        }
        bitmap.asAndroidBitmap()
    }
}

