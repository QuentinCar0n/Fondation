package app.fondation.android.ui.message.markdown

import android.content.ClipData
import android.content.ClipboardManager
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicText
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import app.fondation.android.R
import app.fondation.android.ui.components.LocalToasts
import app.fondation.android.ui.message.media.copyPicture
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.tabular
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.MarkdownTable
import uniffi.fondation_client_core.MarkdownTableFormat
import uniffi.fondation_client_core.TableAlign
import uniffi.fondation_client_core.markdownTableExport
import uniffi.fondation_client_core.markdownTableWidths

private val CellH = 10.dp
private val CellV = 8.dp

/** The texts and the styles of a table, the header first. */
internal class TableCells(val rows: List<List<AnnotatedString>>, val head: List<TextStyle>, val body: List<TextStyle>) {
    fun style(row: Int, column: Int) = if (row == 0) head[column] else body[column]
}

@Composable
internal fun rememberTableCells(table: MarkdownTable, style: MessageStyle): TableCells {
    val host = LocalMessageHost.current
    val colors = MessageColors.current
    val muted = Fondation.colors.panel.fgMuted
    val size = style.units(style.size - 1f)
    val code = TextStyle(fontSize = style.units(style.size - 2.5f))
    return remember(table, style, colors, muted, size) {
        fun align(a: TableAlign) = when (a) { TableAlign.TRAILING -> TextAlign.End; TableAlign.CENTER -> TextAlign.Center; else -> TextAlign.Start }
        fun text(t: uniffi.fondation_client_core.MarkdownText) = annotated(t, style, code, colors, host::openLink)
        val base = style.text.copy(fontSize = size)
        TableCells(
            listOf(table.columns.map { text(it.header) }) + table.rows.map { row -> row.map(::text) },
            head = table.columns.map { base.copy(fontWeight = FontWeight.Medium, color = muted, lineHeight = 1.5.em, textAlign = align(it.align)) },
            body = table.columns.map { c -> base.copy(textAlign = align(c.align)).let { if (c.numeric) it.tabular() else it } },
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
fun TableBlock(table: MarkdownTable, style: MessageStyle) {
    val cells = rememberTableCells(table, style)
    val measurer = rememberTextMeasurer(0)
    val density = LocalDensity.current
    // One line per cell: the core shares the width from there.
    val natural = remember(cells, density) {
        table.columns.indices.map { c -> cells.rows.indices.maxOf { r -> cells.rows[r].getOrNull(c)?.let { measurer.measure(it, cells.style(r, c), softWrap = false).size.width } ?: 0 } / density.density.toDouble() }
    }
    var menu by remember { mutableStateOf(false) }
    val haptics = rememberHaptics()
    val line = Fondation.colors.panel.hairline
    val shape = RoundedCornerShape(12.dp)
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val plan = remember(natural, maxWidth) { markdownTableWidths(natural, table.columns.map { it.compressible }, maxWidth.value.toDouble()) }
        val scroll = rememberScrollState()
        Box(
            Modifier.clip(shape).border(Dimens.hairline, line, shape)
                .combinedClickable(remember { MutableInteractionSource() }, null, onLongClick = { haptics.play(HapticLevel.Tap); menu = true }, onLongClickLabel = stringResource(R.string.copy_table)) {},
        ) {
            Column(if (plan.scrolls) Modifier.horizontalScroll(scroll) else Modifier) {
                cells.rows.forEachIndexed { r, row ->
                    val label = table.rowLabels.getOrNull(r).orEmpty()
                    if (r > 0) {
                        val inset = if (r == 1) 0.dp else CellH
                        Box(
                            Modifier.width(plan.widths.sum().dp).padding(horizontal = inset).height(if (r == 1) 1.dp else Dimens.hairline)
                                .background(if (r == 1) line else Fondation.colors.panel.divider),
                        )
                    }
                    Row(Modifier.clearAndSetSemantics { contentDescription = label }) {
                        row.forEachIndexed { c, text ->
                            BasicText(text, Modifier.alignByBaseline().width(plan.widths[c].dp).padding(horizontal = CellH, vertical = CellV), cells.style(r, c))
                        }
                    }
                }
            }
        }
        DropdownMenu(menu, { menu = false }, containerColor = Fondation.colors.popover) { TableCopies(table, style) { menu = false } }
    }
}

@Composable
private fun TableCopies(table: MarkdownTable, style: MessageStyle, onDone: () -> Unit) {
    val context = LocalContext.current
    val toasts = LocalToasts.current
    val copied = stringResource(R.string.copied)
    val scope = rememberCoroutineScope()
    val picture = rememberTablePicture(table, style)
    fun put(text: String, html: String? = null) {
        val clip = if (html == null) ClipData.newPlainText("table", text) else ClipData.newHtmlText("table", text, html)
        context.getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
        toasts.success(copied)
    }
    fun export(format: MarkdownTableFormat) = markdownTableExport(table.markdown, format)
    val entries: List<Pair<Int, () -> Unit>> = listOf(
        R.string.copy_as_markdown to { put(export(MarkdownTableFormat.MARKDOWN)) },
        R.string.copy_as_tsv to { put(export(MarkdownTableFormat.TSV)) },
        R.string.copy_as_csv to { put(export(MarkdownTableFormat.CSV)) },
        R.string.copy_as_html to { export(MarkdownTableFormat.HTML).let { put(it, it) } },
        R.string.copy_for_chat to { put(export(MarkdownTableFormat.CHAT), export(MarkdownTableFormat.HTML)) },
        R.string.copy_as_png to { scope.launch { if (copyPicture(context, picture(), "table.png")) toasts.success(copied) }; Unit },
    )
    entries.forEach { (label, run) ->
        DropdownMenuItem(text = { Text(stringResource(label), style = Type.scaled(16), color = Fondation.colors.fg) }, onClick = { run(); onDone() })
    }
}
