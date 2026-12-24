package app.fondation.android.ui.thread.rows

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicText
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import app.fondation.android.R
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.message.markdown.MessageColors
import app.fondation.android.ui.message.markdown.rememberMessageStyle
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.rgb
import app.fondation.android.ui.thread.TimelineActions
import uniffi.fondation_client_core.AssistantCitationChip
import uniffi.fondation_client_core.ComposerContextReference
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineSender
import uniffi.fondation_client_core.TimelineSenderKind
import uniffi.fondation_client_core.TimelineUserMessage
import uniffi.fondation_client_core.timelineSteer

/** A message of the user, of a guest, of an agent or of an automation. Its actions are behind a long press. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun UserRow(entry: TimelineEntry, message: TimelineUserMessage, actions: TimelineActions) {
    val colors = MessageColors.current
    val haptics = rememberHaptics()
    var menu by remember { mutableStateOf(false) }
    var editing by rememberSaveable { mutableStateOf(false) }
    val sender = message.sender
    val fold = sender?.fold
    var open by rememberSaveable(entry.itemId) { mutableStateOf(false) }
    LaunchedEffect(actions.running) { if (actions.running) editing = false }
    Box(Modifier.fillMaxWidth().testTag("fd.message.user"), Alignment.CenterEnd) {
        Column(
            Modifier.padding(start = 56.dp).combinedClickable(
                remember { MutableInteractionSource() }, null, onLongClickLabel = stringResource(R.string.message_actions), onLongClick = { haptics.play(HapticLevel.Tap); menu = true },
            ) {},
            Arrangement.spacedBy(6.dp), Alignment.End,
        ) {
            if (fold != null) BubbleBox(colors.foldedBubble) {
                Column {
                    SenderFold(sender, open) { haptics.play(HapticLevel.Select); open = !open }
                    if (open && message.hasBubble) Box(Modifier.padding(start = 14.dp, end = 14.dp, bottom = 10.dp)) { BubbleContent(entry, message, actions) }
                }
            } else {
                sender?.let { SenderLine(it) }
                if (message.hasBubble) BubbleBox(colors.bubble, tint = sender?.kind == TimelineSenderKind.GUEST) {
                    Box(Modifier.padding(horizontal = 14.dp, vertical = 10.dp)) { BubbleContent(entry, message, actions) }
                }
            }
            if (fold == null || open) {
                message.healthSummary?.let { HealthChip(it) }
                if (message.attachments.isNotEmpty()) MessageAttachments(message.attachments)
                message.steer?.let { SteerMark(it.unread, message.fullText, actions) }
                sender?.let { SenderLinks(it, actions) }
            }
        }
        MessageMenu(menu, message, actions, onEdit = { editing = true }) { menu = false }
    }
    if (editing) EditFromHere(message, { editing = false }) { files -> editing = false; actions.editFromHere(entry, message, files) }
}

@Composable
private fun BubbleContent(entry: TimelineEntry, message: TimelineUserMessage, actions: TimelineActions) {
    val style = rememberMessageStyle()
    val limit = message.lineLimit?.toInt()
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        message.citations.forEach { QuoteChip(it, actions) }
        if (message.contexts.isNotEmpty()) ContextChips(message.contexts)
        if (message.showsText) {
            val text = style.text.copy(color = MessageColors.current.bubbleText, lineHeight = 1.3.em)
            if (message.skills.isEmpty()) BasicText(message.text, style = text, maxLines = limit ?: Int.MAX_VALUE, overflow = TextOverflow.Clip)
            else SkillText(message.text, message.skills, text, limit, actions)
        }
        if (message.isLong) LinkButton(
            stringResource(if (limit != null) R.string.show_full_message else R.string.show_less), { actions.setMessageOpen(entry.itemId, limit != null) }, Modifier.heightIn(max = 28.dp),
            size = 12, weight = FontWeight.Medium, color = Fondation.colors.muted,
        )
    }
}

@Composable
private fun MessageMenu(open: Boolean, message: TimelineUserMessage, actions: TimelineActions, onEdit: () -> Unit, onDismiss: () -> Unit) {
    val copy = rememberCopy()
    DropdownMenu(open, onDismiss, containerColor = Fondation.colors.popover) {
        @Composable
        fun entry(label: Int, symbol: Sym, enabled: Boolean = true, run: () -> Unit) = DropdownMenuItem(
            text = { Text(stringResource(label), style = Type.scaled(16), color = Fondation.colors.fg.copy(alpha = if (enabled) 1f else 0.5f)) },
            leadingIcon = { Symbol(symbol, 16, tint = Fondation.colors.fg) }, enabled = enabled, onClick = { onDismiss(); run() },
        )
        entry(R.string.copy, Sym.Copy) { copy(message.fullText) }
        entry(R.string.copy_prompt_link, Sym.Link) { copy(message.link) }
        entry(R.string.edit_from_here, Sym.Undo, message.canEdit && actions.canAct, onEdit)
    }
}

/** Rewinds the chat. The files come back too only when a checkpoint stands before the message. */
@Composable
private fun EditFromHere(message: TimelineUserMessage, onDismiss: () -> Unit, onEdit: (revertFiles: Boolean) -> Unit) {
    val c = Fondation.colors
    AlertDialog(
        onDismissRequest = onDismiss, containerColor = c.popover, titleContentColor = c.fg,
        title = { Text(stringResource(R.string.edit_from_here_title), style = DataType.headline) },
        text = { Text(stringResource(R.string.edit_from_here_detail), style = DataType.subheadline, color = c.muted) },
        confirmButton = {
            Column(horizontalAlignment = Alignment.End) {
                TextButton({ onEdit(true) }, enabled = message.canRevertFiles) { Text(stringResource(R.string.revert_files_too), color = c.danger.copy(alpha = if (message.canRevertFiles) 1f else 0.4f)) }
                TextButton({ onEdit(false) }) { Text(stringResource(R.string.revert_keep_changes), color = c.primary, fontWeight = FontWeight.SemiBold) }
                TextButton(onDismiss) { Text(stringResource(R.string.cancel), color = c.primary) }
            }
        },
    )
}

@Composable
private fun SenderFold(sender: TimelineSender, open: Boolean, onToggle: () -> Unit) {
    val fold = sender.fold ?: return
    val c = Fondation.colors
    Row(
        Modifier.foldLine(open, if (open) fold.hintOpen else fold.hintClosed, onToggle).semantics { contentDescription = fold.accessibilityLabel }.heightIn(min = 40.dp).padding(horizontal = 14.dp, vertical = 8.dp),
        Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
    ) {
        Symbol(symbolOf(sender.symbol, Sym.Chats), 13, tint = c.muted)
        Text(fold.label, style = Type.scaled(14, FontWeight.Medium), color = c.muted, maxLines = 1)
        Text(fold.summary, Modifier.weight(1f, fill = false), style = Type.scaled(14), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
        FoldMark(open, 11, down = true, tint = c.muted)
    }
}

@Composable
private fun SenderLine(sender: TimelineSender) {
    val guest = sender.kind == TimelineSenderKind.GUEST
    val ink = if (guest) rgb(0xBF26D4) else Fondation.colors.tertiary
    Row(Modifier.padding(end = 4.dp).semantics(mergeDescendants = true) { contentDescription = sender.accessibilityLabel }, Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
        sender.symbol?.let { Symbol(symbolOf(it, Sym.Chats), 10, tint = ink) }
        Text(sender.label, style = Type.scaled(if (guest) 11 else 10.5f, if (guest) FontWeight.Medium else FontWeight.Normal), color = ink, maxLines = 1)
    }
}

@Composable
private fun SenderLinks(sender: TimelineSender, actions: TimelineActions) {
    val muted = Fondation.colors.muted
    sender.threadId?.let { id -> LinkButton(stringResource(R.string.open_thread), { actions.openThread(id) }, Modifier.heightIn(max = 28.dp), size = 12, weight = FontWeight.Normal, color = muted) }
    if (sender.opensAutomation) LinkButton(stringResource(R.string.open_automation), actions::openAutomations, Modifier.heightIn(max = 28.dp), size = 12, weight = FontWeight.Normal, color = muted)
}

/** A quote sent with the message: a tap shows it whole. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun QuoteChip(chip: AssistantCitationChip, actions: TimelineActions) {
    val c = Fondation.colors
    val copy = rememberCopy()
    var menu by remember { mutableStateOf(false) }
    Box {
        Row(
            Modifier.combinedClickable(remember { MutableInteractionSource() }, null, onLongClick = { menu = true }) { actions.openQuote(chip.citation) }.semantics { contentDescription = chip.accessibilityLabel }
                .background(MessageColors.current.ink.copy(alpha = 0.08f), CircleShape).padding(horizontal = 10.dp, vertical = 6.dp),
            Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
        ) {
            Symbol(Sym.Quote, 11, tint = c.muted)
            Text(chip.label, style = Type.scaled(13), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        DropdownMenu(menu, { menu = false }, containerColor = c.popover) {
            Text(stringResource(R.string.assistant_quote), Modifier.padding(horizontal = 12.dp, vertical = 6.dp), style = Type.scaled(12, FontWeight.Medium), color = c.muted)
            DropdownMenuItem(text = { Text(stringResource(R.string.open_quote), style = Type.scaled(16), color = c.fg) }, onClick = { menu = false; actions.openQuote(chip.citation) })
            DropdownMenuItem(text = { Text(stringResource(R.string.copy_quote), style = Type.scaled(16), color = c.fg) }, onClick = { menu = false; copy(chip.citation.text) })
        }
    }
}

/** What was attached to the message as context. The sheet of each one belongs to the attachments area. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ContextChips(contexts: List<ComposerContextReference>) {
    val c = Fondation.colors
    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        contexts.forEach {
            Row(Modifier.background(MessageColors.current.ink.copy(alpha = 0.08f), CircleShape).padding(horizontal = 10.dp, vertical = 6.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
                Symbol(if (it.available) Sym.Attach else Sym.Warning, 11, tint = c.muted)
                Text(it.label, style = Type.scaled(13), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

/** The summary a chat started from Health carries. Its title and its card belong to the health area. */
@Composable
private fun HealthChip(summary: String) {
    val c = Fondation.colors
    var open by rememberSaveable { mutableStateOf(false) }
    Column(horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(
            Modifier.foldLine(open) { open = !open }.background(c.chip, CircleShape).padding(horizontal = 10.dp, vertical = 6.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
        ) {
            Symbol(Sym.HeartFilled, 11, tint = c.danger)
            Text(stringResource(R.string.health_summary), style = Type.scaled(13), color = c.fg)
            FoldMark(open, 10, down = true)
        }
        if (open) DetailBox { SelectableDetail(summary, mono = true) }
    }
}

/** The arrow under a message sent while the agent works, with words only until the agent reads it. */
@Composable
private fun SteerMark(unread: Boolean, text: String, actions: TimelineActions) {
    val c = Fondation.colors
    val record = actions.steerRecord(text)
    val steer = remember(unread, record) { timelineSteer(unread, true, record?.help, record?.alsoQueued == true) }
    var menu by remember { mutableStateOf(false) }
    val also = stringResource(R.string.also_run_after)
    Box {
        Row(
            Modifier.then(if (record?.alsoQueued == false) Modifier.pressable({ menu = true }, label = also) else Modifier).padding(end = 4.dp)
                .semantics(mergeDescendants = true) { contentDescription = steer.accessibilityLabel; stateDescription = steer.help },
            Arrangement.spacedBy(4.dp), Alignment.CenterVertically,
        ) {
            Symbol(Sym.Steer, 10, tint = c.muted)
            steer.label?.let { Text(it, style = Type.scaled(12), color = c.muted) }
            if (record?.alsoQueued == true) Symbol(Sym.SaveBelow, 10, tint = c.muted)
        }
        DropdownMenu(menu, { menu = false }, containerColor = c.popover) {
            Text(steer.help, Modifier.padding(horizontal = 12.dp, vertical = 6.dp), style = Type.scaled(12), color = c.muted)
            DropdownMenuItem(text = { Text(also, style = Type.scaled(16), color = c.fg) }, onClick = { menu = false; record?.let { actions.alsoQueue(it.clientMsgId) } })
        }
    }
}
