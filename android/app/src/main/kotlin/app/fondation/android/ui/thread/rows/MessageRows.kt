package app.fondation.android.ui.thread.rows

import android.text.format.DateFormat
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.message.markdown.LocalReplyActions
import app.fondation.android.ui.message.markdown.MarkdownBlocks
import app.fondation.android.ui.message.markdown.MarkdownText
import app.fondation.android.ui.message.markdown.MessageColors
import app.fondation.android.ui.message.markdown.ReplyAction
import app.fondation.android.ui.message.markdown.ReplyActions
import app.fondation.android.ui.message.markdown.rememberMessageStyle
import app.fondation.android.ui.message.markdown.shareText
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.TimelineActions
import app.fondation.android.ui.thread.feed.ReplyItem
import app.fondation.android.ui.thread.feed.ThreadKeys
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import kotlinx.coroutines.delay
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineReply
import uniffi.fondation_client_core.TimelineRowContent
import uniffi.fondation_client_core.spokenReply

/** Time of a message in the clock of the phone, or the one Settings forces. */
@Composable
fun rememberClock(atMs: Long): String {
    val context = LocalContext.current
    val choice = rememberSetting { text(ThreadKeys.TIME_FORMAT) }
    return remember(atMs, choice, context) {
        val day = when (choice) { "24h" -> true; "12h" -> false; else -> DateFormat.is24HourFormat(context) }
        DateTimeFormatter.ofPattern(if (day) "HH:mm" else "h:mm a").format(Instant.ofEpochMilli(atMs).atZone(ZoneId.systemDefault()))
    }
}

/** The actions of a reply, for its bar, its menu and TalkBack. */
@Composable
private fun rememberReplyActions(entry: TimelineEntry, reply: TimelineReply, actions: TimelineActions, onNothingToRead: () -> Unit): List<ReplyAction> {
    val copy = rememberCopy()
    val context = LocalContext.current
    val words = listOf(R.string.copy_message, R.string.share_response, R.string.fork_from_response, R.string.read_aloud, R.string.reply_to_response).map { stringResource(it) }
    val skip = rememberSetting { bool(ThreadKeys.SKIP_CODE) }
    return remember(entry, reply, actions, words, skip) {
        listOf(
            ReplyAction(words[0]) { copy(reply.text) },
            ReplyAction(words[1]) { shareText(context, reply.text) },
            ReplyAction(words[2]) { actions.fork(entry) },
            ReplyAction(words[3]) { if (spokenReply(reply.text, skip) == null) onNothingToRead() else actions.readAloud(entry.itemId, reply.text) },
            ReplyAction(words[4]) { actions.quote(entry.itemId, reply.text) },
        )
    }
}

/** A piece of a reply of the list: its blocks and, under the last one, the bar of the latest reply. */
@Composable
fun ReplyRow(item: ReplyItem, actions: TimelineActions) {
    val entry = (item.row.content as TimelineRowContent.Item).entry
    val blocks = remember(item) { item.doc.blocks.subList(item.from, item.to) }
    ReplyFrame(entry, item.reply, actions, Modifier.testTag("fd.message.assistant"), bar = item.last) {
        val large = item.doc.large
        if (large != null) LargeReply(large.preview, large.notice) { actions.formatLarge(entry.itemId, item.reply.text) }
        else MarkdownBlocks(blocks, item.doc.images, rememberMessageStyle())
    }
}

/** A reply inside an open fold, whole. */
@Composable
fun FoldedReply(entry: TimelineEntry, reply: TimelineReply, actions: TimelineActions) {
    if (reply.text.isNotEmpty()) ReplyFrame(entry, reply, actions, Modifier, bar = false) { MarkdownText(reply.text) }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ReplyFrame(entry: TimelineEntry, reply: TimelineReply, actions: TimelineActions, modifier: Modifier, bar: Boolean, content: @Composable () -> Unit) {
    var nothing by remember { mutableStateOf(false) }
    val all = rememberReplyActions(entry, reply, actions) { nothing = true }
    val haptics = rememberHaptics()
    var menu by remember { mutableStateOf(false) }
    // The latest reply has its bar; the others keep the same actions behind a long press.
    val hidden = !reply.streaming && !reply.showsActions
    val selection = remember(entry.itemId, actions, all, hidden) {
        object : ReplyActions {
            override fun cite(text: String) = actions.quote(entry.itemId, text)
            override val readFrom: (String) -> Unit = { actions.readAloud(entry.itemId, it) }
            override val message = if (hidden) all else emptyList()
        }
    }
    Box(modifier.fillMaxWidth()) {
        Column(
            Modifier.fillMaxWidth()
                .then(
                    if (hidden) Modifier.combinedClickable(remember { MutableInteractionSource() }, null, onLongClick = { haptics.play(HapticLevel.Tap); menu = true }) {}
                        .semantics { customActions = all.map { a -> CustomAccessibilityAction(a.label) { a.run(); true } } }
                    else Modifier,
                ),
            Arrangement.spacedBy(Dimens.replyActionsGap),
        ) {
            CompositionLocalProvider(LocalReplyActions provides selection) { content() }
            if (bar && !reply.streaming && reply.showsActions) ReplyBar(entry, reply, actions, all)
        }
        DropdownMenu(menu, { menu = false }, containerColor = Fondation.colors.popover) {
            all.zip(listOf(Sym.Copy, Sym.Share, Sym.Branch, Sym.Speaker, Sym.Reply)).forEach { (a, symbol) ->
                DropdownMenuItem(
                    text = { Text(a.label, style = Type.scaled(16), color = Fondation.colors.fg) }, leadingIcon = { Symbol(symbol, 16, tint = Fondation.colors.fg) },
                    onClick = { menu = false; a.run() },
                )
            }
        }
    }
    if (nothing) InfoAlert(stringResource(R.string.read_aloud_failed), stringResource(R.string.read_aloud_nothing)) { nothing = false }
}

/** Copy, Share, Fork, Read aloud and the time. The targets of 44 dp overlap the space around the line. */
@Composable
private fun ReplyBar(entry: TimelineEntry, reply: TimelineReply, actions: TimelineActions, all: List<ReplyAction>) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(1_200); copied = false } }
    val ink = Fondation.colors.fg
    val quiet = ink.copy(alpha = 0.35f)
    Row(Modifier.height(32.dp).offset(x = (-14).dp), verticalAlignment = Alignment.CenterVertically) {
        BarButton(if (copied) Sym.Check else Sym.Copy, if (copied) stringResource(R.string.copied) else all[0].label, if (copied) MessageColors.done else quiet) { clipboard.setText(AnnotatedString(reply.text)); copied = true }
        BarButton(Sym.Share, all[1].label, quiet, all[1].run)
        BarButton(Sym.Branch, all[2].label, quiet, all[2].run)
        val mine = actions.reading?.takeIf { it.text == reply.text }
        BarButton(
            when { mine == null -> Sym.Speaker; mine.paused -> Sym.Play; else -> Sym.Stop },
            when { mine == null -> all[3].label; mine.preparing -> stringResource(R.string.cancel_speech); mine.paused -> stringResource(R.string.resume_reading); else -> stringResource(R.string.stop_reading) },
            if (mine == null) quiet else ink, all[3].run,
        )
        if (entry.createdAtMs > 0) Text(rememberClock(entry.createdAtMs), Modifier.padding(start = 6.dp), style = Type.scaled(12).tabular(), color = Fondation.colors.panel.fgMuted)
    }
}

@Composable
private fun BarButton(symbol: Sym, label: String, tint: Color, onClick: () -> Unit) {
    Box(Modifier.width(44.dp).height(32.dp), Alignment.Center) {
        Box(
            Modifier.requiredSize(44.dp).clip(CircleShape).clickable(role = Role.Button, onClick = onClick).semantics { contentDescription = label }, Alignment.Center,
        ) { Symbol(symbol, 13, tint = tint) }
    }
}

/** A text too large to format at once: its beginning, plain, and the button that formats it all. */
@Composable
private fun LargeReply(preview: String, notice: String, onFormat: () -> Unit) {
    val style = rememberMessageStyle()
    var formatting by remember { mutableStateOf(false) }
    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        androidx.compose.foundation.text.selection.SelectionContainer { androidx.compose.foundation.text.BasicText(preview, style = style.text) }
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(notice, Modifier.weight(1f, fill = false), style = Type.scaled(15), color = Fondation.colors.muted)
            if (formatting) { val label = stringResource(R.string.formatting_message); Spinner(Modifier.semantics { contentDescription = label }) }
            else LinkButton(stringResource(R.string.show_full_message), { formatting = true; onFormat() })
        }
    }
}

/** The bubble of a message: soft, at the right, with at least 56 dp free at its left. */
@Composable
fun BubbleBox(fill: Color, tint: Boolean = false, content: @Composable () -> Unit) {
    val color = if (tint) MessageColors.guest.copy(alpha = 0.14f).compositeOver(fill) else fill
    Box(Modifier.clip(RoundedCornerShape(20.dp)).background(color).animateContentSize()) { content() }
}

@Composable
internal fun Modifier.foldState(open: Boolean): Modifier {
    val state = stringResource(if (open) R.string.expanded else R.string.collapsed)
    return semantics { stateDescription = state }.heightIn(min = 40.dp)
}
