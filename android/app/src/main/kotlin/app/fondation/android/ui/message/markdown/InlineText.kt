package app.fondation.android.ui.message.markdown

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.text.contextmenu.builder.item
import androidx.compose.foundation.text.contextmenu.data.TextContextMenuKeys
import androidx.compose.foundation.text.contextmenu.modifier.appendTextContextMenuComponents
import androidx.compose.foundation.text.contextmenu.modifier.filterTextContextMenuComponents
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.isSpecified
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventTimeoutCancellationException
import androidx.compose.ui.input.pointer.changedToUpIgnoreConsumed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import app.fondation.android.R
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.rememberHaptics
import uniffi.fondation_client_core.MarkdownLink
import uniffi.fondation_client_core.MarkdownText
import uniffi.fondation_client_core.markdownSelection

/** A text of the core as Compose draws it. [onLink] serves TalkBack and the keyboard; fingers go through [linkGestures]. */
internal fun annotated(text: MarkdownText, style: MessageStyle, codeSize: TextStyle, colors: MessageColors, onLink: ((MarkdownLink) -> Unit)?): AnnotatedString =
    buildAnnotatedString {
        append(text.text)
        for (s in text.spans) {
            val from = s.start.toInt()
            val to = s.end.toInt()
            val link = s.link
            addStyle(
                SpanStyle(
                    color = when { link != null -> MessageColors.link; s.code -> colors.codeText; else -> Color.Unspecified },
                    fontSize = if (s.code) codeSize.fontSize else androidx.compose.ui.unit.TextUnit.Unspecified,
                    fontFamily = if (s.code) style.mono else null,
                    background = if (s.code) colors.codeFill else Color.Unspecified,
                    fontWeight = if (s.bold) FontWeight.SemiBold else null,
                    fontStyle = if (s.italic) FontStyle.Italic else null,
                    textDecoration = if (s.strike) TextDecoration.LineThrough else null,
                ),
                from, to,
            )
            if (link != null && onLink != null) addLink(LinkAnnotation.Clickable(link.url) { onLink(link) }, from, to)
        }
    }

/**
 * One text of a message: selected with a long press, its links opened with a tap, their menu with a
 * long press on them. The selection stays inside the text, as on the iPhone.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun SelectableText(
    text: MarkdownText, style: MessageStyle, modifier: Modifier = Modifier, textStyle: TextStyle = style.text, heading: Boolean = false, muted: Boolean = false,
) {
    val host = LocalMessageHost.current
    val colors = MessageColors.current
    val secondary = Fondation.colors.muted
    var model by remember { mutableStateOf<uniffi.fondation_client_core.MarkdownLinkTarget.Model?>(null) }
    val open: (MarkdownLink) -> Unit = remember(host) {
        { link -> (link.target as? uniffi.fondation_client_core.MarkdownLinkTarget.Model)?.let { model = it } ?: host.openLink(link) }
    }
    val codeStyle = TextStyle(fontSize = style.units(style.size - 1.5f))
    val shown = remember(text, style, colors, codeStyle, open) { annotated(text, style, codeStyle, colors, open) }
    val selection = remember(text) { TextSelection() }
    val layout = remember { arrayOfNulls<TextLayoutResult>(1) }
    var menu by remember { mutableStateOf<Pair<MarkdownLink, Offset>?>(null) }
    val haptics = rememberHaptics()
    Box(modifier) {
        selection.Container(
            Modifier.selectionMenu(text, selection, heading).linkGestures(
                text, { layout[0] }, selection, onTap = open, onHold = { link, at -> haptics.play(HapticLevel.Tap); menu = link to at },
            ),
        ) {
            BasicText(
                shown, if (heading) Modifier.semantics { heading() } else Modifier,
                style = textStyle.merge(
                    color = if (muted) secondary else textStyle.color.takeIf { it.isSpecified } ?: colors.text,
                    textDecoration = if (muted) TextDecoration.LineThrough else null,
                ),
                onTextLayout = { layout[0] = it },
            )
        }
        menu?.let { (link, at) -> LinkMenu(link, at, open) { menu = null } }
    }
    model?.let { InfoAlert(it.label, "${it.providerLabel}\n${it.source}") { model = null } }
}

/** The link under a finger, if any: the text of the link must really be there, not the empty end of its line. */
private fun MarkdownText.linkAt(position: Offset, layout: TextLayoutResult?): MarkdownLink? {
    layout ?: return null
    if (position.y < 0 || position.y > layout.size.height) return null
    val line = layout.getLineForVerticalPosition(position.y)
    if (position.x < layout.getLineLeft(line) || position.x > layout.getLineRight(line)) return null
    val at = layout.getOffsetForPosition(position)
    return spans.firstOrNull { it.link != null && at >= it.start.toInt() && at <= it.end.toInt() }?.link
}

private fun Modifier.linkGestures(
    text: MarkdownText, layout: () -> TextLayoutResult?, selection: TextSelection, onTap: (MarkdownLink) -> Unit, onHold: (MarkdownLink, Offset) -> Unit,
): Modifier = if (text.spans.none { it.link != null }) this else pointerInput(text, onTap) {
    awaitEachGesture {
        // Before the text: a press on a link is the link's, not the start of a selection.
        val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
        val link = text.linkAt(down.position, layout()) ?: return@awaitEachGesture
        if (selection.range != null) return@awaitEachGesture
        selection.blocked = true
        try {
            val up = try {
                withTimeout(viewConfiguration.longPressTimeoutMillis) {
                    var result: Boolean? = null
                    while (result == null) {
                        val change = awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull { it.id == down.id }
                        result = when {
                            change == null || (change.position - down.position).getDistance() > viewConfiguration.touchSlop -> false
                            change.changedToUpIgnoreConsumed() -> { change.consume(); true }
                            else -> null
                        }
                    }
                    result
                }
            } catch (_: PointerEventTimeoutCancellationException) {
                null
            }
            when (up) {
                true -> onTap(link)
                false -> Unit
                null -> {
                    onHold(link, down.position)
                    do { val e = awaitPointerEvent(PointerEventPass.Initial); e.changes.forEach { it.consume() } } while (e.changes.any { it.pressed })
                }
            }
        } finally {
            selection.blocked = false
        }
    }
}

/**
 * The menu of a selection, in the order of the iPhone: Cite, Read from here, Select All, Copy, then
 * the copies as Markdown and of the pictures, then the actions of the whole reply when it has no bar.
 * What the system adds for the text (a phone number, a translation) stays.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun Modifier.selectionMenu(text: MarkdownText, selection: TextSelection, heading: Boolean): Modifier {
    val reply = LocalReplyActions.current
    val copy by rememberUpdatedState(rememberCopy())
    val words = SelectionWords(
        stringResource(R.string.cite), stringResource(R.string.read_from_here), stringResource(R.string.select_all), stringResource(R.string.copy),
        stringResource(R.string.copy_as_markdown),
    )
    var tooLong by remember { mutableStateOf(false) }
    if (tooLong) InfoAlert(stringResource(R.string.quote_too_long), stringResource(R.string.quote_too_long_detail)) { tooLong = false }
    // Read when the menu opens, not when the text is drawn.
    return filterTextContextMenuComponents { it.key != TextContextMenuKeys.CopyKey && it.key != TextContextMenuKeys.SelectAllKey }
        .appendTextContextMenuComponents {
            val range = selection.range ?: return@appendTextContextMenuComponents
            val s = markdownSelection(text, range.first.toUInt(), (range.last + 1).toUInt(), heading)
            if (s.text.isEmpty()) return@appendTextContextMenuComponents
            fun add(key: String, label: String, keep: Boolean = false, run: () -> Unit) =
                item(key, label) { run(); if (!keep) selection.clear(); close() }
            if (reply != null) {
                add("cite", words.cite) { if (s.tooLongToCite) tooLong = true else reply.cite(s.text) }
                reply.readFrom?.let { read -> add("read", words.read) { read(s.fromHere) } }
            }
            if (s.canSelectAll) add("all", words.all, keep = true) { selection.selectAll(text.text.length) }
            add("copy", words.copy) { copy(text.text.substring(range.first, range.last + 1)) }
            add("markdown", words.markdown) { copy(s.markdown) }
            s.copyImagesTitle?.let { add("images", it) { copy(s.imageUrls.joinToString("\n")) } }
            reply?.message?.forEach { a -> add("message-${a.label}", a.label) { a.run() } }
        }
}

private class SelectionWords(val cite: String, val read: String, val all: String, val copy: String, val markdown: String)
