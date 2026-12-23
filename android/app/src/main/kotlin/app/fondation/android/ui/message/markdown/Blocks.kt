package app.fondation.android.ui.message.markdown

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicText
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.message.media.MediaBlock
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.list.BlockGap
import uniffi.fondation_client_core.MarkdownBlock
import uniffi.fondation_client_core.MarkdownBullet
import uniffi.fondation_client_core.MarkdownCodeKind
import uniffi.fondation_client_core.MarkdownNumbered

/** Blocks under each other. A block that did not change is not drawn again. */
@Composable
fun MarkdownBlocks(blocks: List<MarkdownBlock>, images: List<String>, style: MessageStyle, modifier: Modifier = Modifier) {
    Column(modifier.fillMaxWidth(), Arrangement.spacedBy(BlockGap)) {
        blocks.forEach { MarkdownBlockView(it, images, style) }
    }
}

@Composable
fun MarkdownBlockView(block: MarkdownBlock, images: List<String>, style: MessageStyle) {
    when (block) {
        is MarkdownBlock.Paragraph -> SelectableText(block.text, style)
        is MarkdownBlock.Heading -> {
            val size = style.size + when (block.level.toInt()) { 0, 1 -> 4; 2 -> 2; else -> 0 }
            SelectableText(
                block.text, style, Modifier.padding(top = 4.dp), style.text.copy(fontSize = style.units(size.toFloat()), fontWeight = HeadingWeight), heading = true,
            )
        }
        is MarkdownBlock.Bullets -> Column(verticalArrangement = Arrangement.spacedBy(4.dp)) { block.items.forEach { BulletRow(it, style) } }
        is MarkdownBlock.Numbered -> Column(verticalArrangement = Arrangement.spacedBy(4.dp)) { block.items.forEach { NumberedRow(it, style) } }
        is MarkdownBlock.Quote -> QuoteBlock(block, style)
        is MarkdownBlock.Math -> MathBlock(block, style)
        is MarkdownBlock.Code -> when (block.kind) {
            MarkdownCodeKind.MERMAID -> MermaidBlock(block.code, style)
            MarkdownCodeKind.MARKDOWN -> MarkdownFence(block.language, block.code, style)
            MarkdownCodeKind.PLAIN, MarkdownCodeKind.SHELL -> CodeBlock(block.language, block.code, style)
        }
        is MarkdownBlock.Table -> TableBlock(block.table, style)
        is MarkdownBlock.Template -> TemplateCard(block.template)
        is MarkdownBlock.Image -> MediaBlock(block.alt, block.url, images)
    }
}

@Composable
private fun Glyph(text: String, spoken: String, style: MessageStyle, weight: FontWeight = FontWeight.Bold, modifier: Modifier = Modifier) {
    BasicText(text, modifier.clearAndSetSemantics { contentDescription = spoken }, style = style.text.copy(fontWeight = weight, textAlign = TextAlign.Center).tabular())
}

@Composable
private fun BulletRow(item: MarkdownBullet, style: MessageStyle) {
    Row(Modifier.padding(start = if (item.nested) 28.dp else 6.dp), Arrangement.spacedBy(10.dp)) {
        val checked = item.checked
        if (checked != null) TaskBox(checked, style)
        else Glyph(if (item.nested) "◦" else "•", stringResource(if (item.nested) R.string.nested_bullet else R.string.bullet), style, modifier = Modifier.alignByBaseline().width(8.dp))
        SelectableText(item.text, style, Modifier.weight(1f).alignByBaseline(), muted = checked == true)
    }
}

/** Checks for the reader only: nothing is sent. */
@Composable
private fun TaskBox(initial: Boolean, style: MessageStyle) {
    var checked by rememberSaveable(initial) { mutableStateOf(initial) }
    val label = stringResource(R.string.toggle_task)
    val state = stringResource(if (checked) R.string.checked else R.string.unchecked)
    val scale = style.size / style.fontScale
    Box(
        Modifier.width(14.dp).height((style.size * 1.2f).dp).toggleable(checked, role = Role.Checkbox) { checked = it }
            .semantics { contentDescription = label; stateDescription = state },
        Alignment.Center,
    ) {
        Symbol(if (checked) Sym.CheckBox else Sym.CheckBoxEmpty, scale - 1, Modifier.requiredSize((style.size * 1.15f).dp), if (checked) MessageColors.done else Fondation.colors.muted)
    }
}

@Composable
private fun NumberedRow(item: MarkdownNumbered, style: MessageStyle) {
    Row(Modifier.padding(start = if (item.nested) 40.dp else 18.dp), Arrangement.spacedBy(8.dp)) {
        if (item.bullet) Glyph("◦", stringResource(R.string.nested_bullet), style, modifier = Modifier.alignByBaseline().width(8.dp))
        else Glyph("${item.number}.", stringResource(if (item.nested) R.string.nested_item else R.string.list_item, item.number.toInt()), style, FontWeight.Normal, Modifier.alignByBaseline())
        SelectableText(item.text, style, Modifier.weight(1f).alignByBaseline())
    }
}

@Composable
private fun QuoteBlock(block: MarkdownBlock.Quote, style: MessageStyle) {
    val ink = MessageColors.current.ink
    val spoken = stringResource(if (block.nested) R.string.nested_blockquote else R.string.blockquote)
    Row(Modifier.height(IntrinsicSize.Min).semantics { contentDescription = spoken }, Arrangement.spacedBy(10.dp)) {
        if (block.nested) Box(Modifier.width(3.dp).fillMaxHeight().background(ink.copy(alpha = 0.18f), RoundedCornerShape(1.dp)))
        Box(Modifier.width(3.dp).fillMaxHeight().background(ink.copy(alpha = 0.25f), RoundedCornerShape(1.dp)))
        SelectableText(block.text, style, Modifier.weight(1f).alpha(0.85f))
    }
}

@Composable
private fun MathBlock(block: MarkdownBlock.Math, style: MessageStyle) {
    val spoken = stringResource(R.string.math_spoken, block.source)
    Box(Modifier.fillMaxWidth(), Alignment.Center) {
        BasicText(
            block.shown, Modifier.horizontalScroll(rememberScrollState()).padding(vertical = 4.dp).clearAndSetSemantics { contentDescription = spoken },
            style = style.text.copy(fontFamily = FontFamily.Serif, fontStyle = FontStyle.Italic), softWrap = false,
        )
    }
}

/** At least this tall for a finger, without taking the room. */
internal val HeaderTarget = Dimens.target
