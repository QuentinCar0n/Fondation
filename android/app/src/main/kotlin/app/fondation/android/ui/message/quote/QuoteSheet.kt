package app.fondation.android.ui.message.quote

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.FondationSheet
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.components.SheetSize
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.thread.QuoteChoices
import app.fondation.android.ui.thread.QuoteDraft

private val Card = RoundedCornerShape(16.dp)

/**
 * A quoted passage with what stands around it. [onComment] and [onRemove] are there for the quote of
 * the draft; one already sent is read only, with the comment it was sent with.
 */
@Composable
fun QuoteSheet(
    text: String, before: String, after: String, comment: String, onGoToMessage: () -> Unit, onClose: () -> Unit,
    /** Characters the message may still take, for the comment. */
    room: Int = Int.MAX_VALUE, onComment: ((String) -> Unit)? = null, onRemove: (() -> Unit)? = null,
) {
    val c = Fondation.colors
    var typed by rememberSaveable { mutableStateOf(comment) }
    val changed = typed.trim() != comment
    val tooLong = changed && typed.trim().length > room
    // Saved when the sheet closes, whatever closes it.
    val close = { if (!tooLong) { if (changed) onComment?.invoke(typed.trim()); onClose() } }
    FondationSheet(close, size = SheetSize.Medium) {
        SheetHeader(stringResource(R.string.title_quote), trailing = { SymbolButton(Sym.Close, stringResource(R.string.close_quote), close, box = 44, tint = c.fg, enabled = !tooLong) })
        Column(Modifier.verticalScroll(rememberScrollState()).imePadding().navigationBarsPadding().padding(start = 20.dp, end = 20.dp, top = 12.dp, bottom = 20.dp), Arrangement.spacedBy(24.dp)) {
            Row(Modifier.fillMaxWidth().height(IntrinsicSize.Min).background(c.card, Card).padding(16.dp), Arrangement.spacedBy(12.dp)) {
                Box(Modifier.width(4.dp).fillMaxHeight().background(c.primary, CircleShape))
                SelectionContainer(Modifier.weight(1f)) {
                    Text(
                        buildAnnotatedString {
                            append(before)
                            withStyle(SpanStyle(c.fg, fontWeight = FontWeight.Medium)) { append(text) }
                            append(after)
                        },
                        style = Type.scaled(16), color = c.muted,
                    )
                }
            }
            if (onComment != null) CommentField(typed, tooLong) { typed = it.take(QuoteDraft.MAX_COMMENT) }
            else if (comment.isNotEmpty()) Section {
                SelectionContainer { Text(comment, Modifier.fillMaxWidth().background(c.card, Card).padding(16.dp), style = Type.scaled(16), color = c.fg) }
            }
            Column(Modifier.fillMaxWidth().background(c.card, Card)) {
                Line(Sym.TrendUp, stringResource(R.string.go_to_message)) { if (!tooLong) { close(); onGoToMessage() } }
                HorizontalDivider(Modifier.padding(start = 52.dp), color = c.border)
                CopyLine(text)
                onRemove?.let { remove ->
                    HorizontalDivider(Modifier.padding(start = 52.dp), color = c.border)
                    Line(Sym.Delete, stringResource(R.string.remove_from_draft), danger = true) { onClose(); remove() }
                }
            }
        }
    }
}

@Composable
private fun Section(content: @Composable () -> Unit) = Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    Text(stringResource(R.string.comment_header), Modifier.padding(start = 16.dp), style = Type.scaled(13, FontWeight.SemiBold), color = Fondation.colors.muted)
    content()
}

@Composable
private fun CommentField(value: String, tooLong: Boolean, onChange: (String) -> Unit) = Section {
    val c = Fondation.colors
    val label = stringResource(R.string.comment_on_quote)
    Column(Modifier.fillMaxWidth().background(c.card, Card)) {
        BasicTextField(
            value, onChange, Modifier.fillMaxWidth().heightIn(min = 96.dp).padding(horizontal = 16.dp, vertical = 12.dp).semantics { contentDescription = label },
            textStyle = Type.scaled(16).copy(color = c.fg), minLines = 4, maxLines = 12, cursorBrush = SolidColor(c.primary),
            decorationBox = { field -> Box { if (value.isEmpty()) Text(stringResource(R.string.comment_placeholder), style = Type.scaled(16), color = c.muted); field() } },
        )
        if (tooLong) Text(stringResource(R.string.comment_too_long), Modifier.padding(start = 16.dp, end = 16.dp, bottom = 12.dp), style = Type.scaled(15), color = c.muted)
    }
}

@Composable
private fun CopyLine(text: String) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val haptics = rememberHaptics()
    var copied by remember { mutableStateOf(false) }
    Line(Sym.Copy, stringResource(if (copied) R.string.copied else R.string.copy_quote)) { clipboard.setText(AnnotatedString(text)); haptics.play(HapticLevel.Success); copied = true }
}

@Composable
private fun Line(symbol: Sym, label: String, danger: Boolean = false, onClick: () -> Unit) {
    val ink = if (danger) Fondation.colors.danger else Fondation.colors.fg
    Row(Modifier.fillMaxWidth().heightIn(min = 50.dp).pressable(onClick).padding(horizontal = 16.dp), Arrangement.spacedBy(14.dp), Alignment.CenterVertically) {
        Box(Modifier.width(22.dp), Alignment.Center) { Symbol(symbol, 16, tint = ink) }
        Text(label, style = Type.scaled(16), color = ink)
    }
}

/** The passage stands several times in the reply: which one was meant. */
@Composable
fun QuoteSourceSheet(choices: QuoteChoices, onPick: (QuoteDraft) -> Unit, onClose: () -> Unit) {
    val c = Fondation.colors
    FondationSheet(onClose, size = SheetSize.Medium) {
        SheetHeader(stringResource(R.string.title_choose_quote_source), leading = { app.fondation.android.ui.components.LinkButton(stringResource(R.string.cancel), onClose, size = 16, weight = FontWeight.Normal) })
        Column(Modifier.verticalScroll(rememberScrollState()).navigationBarsPadding().padding(16.dp), Arrangement.spacedBy(8.dp)) {
            Text(stringResource(R.string.choose_quote_detail), Modifier.padding(horizontal = 16.dp), style = Type.scaled(13), color = c.muted)
            Column(Modifier.fillMaxWidth().background(c.groupedCard, Card)) {
                choices.places.forEachIndexed { i, place ->
                    if (i > 0) HorizontalDivider(Modifier.padding(start = 16.dp), color = c.border)
                    Column(Modifier.fillMaxWidth().pressable({ onPick(QuoteDraft(choices.itemId, choices.text, place)) }).padding(horizontal = 16.dp, vertical = 11.dp), Arrangement.spacedBy(2.dp)) {
                        Text(stringResource(R.string.occurrence, i + 1, choices.places.size), style = Type.scaled(15), color = c.fg)
                        Text(place.before + choices.text + place.after, style = Type.scaled(12), color = c.muted, maxLines = 3, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis)
                    }
                }
            }
        }
    }
}
