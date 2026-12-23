package app.fondation.android.ui.thread.rows

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.border
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.rememberVerifiedCopy
import app.fondation.android.ui.message.markdown.CopyButton
import app.fondation.android.ui.message.markdown.MessageColors
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.LocalTextSettings
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.TimelineActions
import uniffi.fondation_client_core.TimelineCommand
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineNotice
import uniffi.fondation_client_core.TimelineReasoning
import uniffi.fondation_client_core.TimelineToolLine
import uniffi.fondation_client_core.timelineCommandOutput

/** What the agent thought: one line, the whole text once open. A long press copies it. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun ReasoningRow(entry: TimelineEntry, reasoning: TimelineReasoning) {
    val c = Fondation.colors
    val codex = LocalTextSettings.current.monoStatus
    var open by rememberSaveable(entry.itemId) { mutableStateOf(false) }
    var menu by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val copy = rememberVerifiedCopy { failed = true }
    val spoken = if (open) reasoning.label else listOfNotNull(reasoning.label, reasoning.summary).joinToString(" ")
    val state = stringResource(if (open) R.string.expanded else R.string.collapsed)
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Box {
            Row(
                Modifier.combinedClickable(remember { MutableInteractionSource() }, null, onLongClickLabel = stringResource(R.string.copy_thought), onLongClick = { if (reasoning.text.isNotEmpty()) menu = true }) { open = !open }
                    .semantics { contentDescription = spoken; stateDescription = state }.padding(vertical = 4.dp),
                Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
            ) {
                Text(reasoning.label, style = Type.status(12.5f, FontWeight.Medium).let { if (codex) it.copy(fontStyle = FontStyle.Italic) else it }, color = c.muted)
                if (!open) reasoning.summary?.let { Text(it, Modifier.weight(1f, fill = false), style = Type.scaled(12.5f), color = c.tertiary, maxLines = 1, overflow = TextOverflow.Ellipsis) }
                FoldMark(open, 9.5f, tint = c.tertiary)
            }
            DropdownMenu(menu, { menu = false }, containerColor = c.popover) {
                DropdownMenuItem(text = { Text(stringResource(R.string.copy_thought), style = Type.scaled(16), color = c.fg) }, leadingIcon = { Symbol(Sym.Copy, 16, tint = c.fg) }, onClick = { menu = false; copy(reasoning.text) })
            }
        }
        if (open) DetailBox { SelectableDetail(reasoning.text) }
    }
    if (failed) InfoAlert(stringResource(R.string.copy_thought_failed), stringResource(R.string.copy_thought_retry)) { failed = false }
}

/** A command: its output opens under it, from its end. A long press copies the command. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun CommandRow(entry: TimelineEntry, command: TimelineCommand, actions: TimelineActions) {
    val c = Fondation.colors
    val haptics = rememberHaptics()
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    var open by rememberSaveable(entry.itemId) { mutableStateOf(false) }
    val state = stringResource(if (open) R.string.expanded else R.string.collapsed)
    Column {
        Row(
            Modifier.fillMaxWidth().combinedClickable(
                remember { MutableInteractionSource() }, null, onClickLabel = stringResource(if (open) R.string.hide_details else R.string.show_details), onLongClickLabel = stringResource(R.string.copy),
                onLongClick = { clipboard.setText(AnnotatedString(command.command)); haptics.play(HapticLevel.Tap) },
            ) { haptics.play(HapticLevel.Select); open = !open }.semantics { contentDescription = command.accessibilityLabel; stateDescription = state }.padding(vertical = 5.dp),
            Arrangement.spacedBy(8.dp),
        ) {
            Slot18 { Symbol(if (command.failed) Sym.CancelCircle else Sym.Terminal, 12, tint = if (command.failed) c.danger.copy(alpha = 0.7f) else c.tertiary) }
            Text(command.command, Modifier.weight(1f), style = Type.scaled(13, design = FontDesign.Monospaced), color = c.muted, maxLines = if (open) Int.MAX_VALUE else 1, overflow = TextOverflow.Ellipsis)
            command.duration?.takeIf { command.showsDuration || open }?.let { Text(it, style = Type.scaled(11).tabular(), color = c.tertiary) }
        }
        if (open) CommandOutputBox(entry, command, actions)
    }
}

@Composable
private fun CommandOutputBox(entry: TimelineEntry, command: TimelineCommand, actions: TimelineActions) {
    val c = Fondation.colors
    val id = command.commandId
    val output by remember(id) { if (id == null) kotlinx.coroutines.flow.MutableStateFlow(app.fondation.android.data.CommandOutput(output = "")) else actions.commandOutput(id) }.collectAsStateWithLifecycle()
    val shown = remember(output, command.exitCode) { timelineCommandOutput(output.output, output.error, command.exitCode, entry.createdAtMs) }
    Column(Modifier.padding(start = 26.dp, top = 6.dp), Arrangement.spacedBy(6.dp)) {
        shown.message?.let { Text(it, style = Type.scaled(11, design = FontDesign.Monospaced), color = c.muted) }
        if (shown.isCut) Text(stringResource(R.string.earlier_output), style = Type.scaled(10), color = c.muted)
        shown.text?.let { text ->
            val scroll = rememberScrollState()
            LaunchedEffect(text) { scroll.scrollTo(Int.MAX_VALUE) }
            Box(Modifier.fillMaxWidth().background(MessageColors.current.ink.copy(alpha = if (c.dark) 0.06f else 0.04f), RoundedCornerShape(10.dp))) {
                Column(Modifier.heightIn(max = 220.dp).verticalScroll(scroll).padding(10.dp), Arrangement.spacedBy(4.dp)) {
                    SelectionContainer { Text(text.trimEnd('\n'), Modifier.padding(end = 20.dp), style = Type.scaled(11.5f, design = FontDesign.Monospaced), color = c.muted) }
                    shown.exitLine?.let { Text(it, style = Type.scaled(11, design = FontDesign.Monospaced), color = c.danger.copy(alpha = 0.8f)) }
                }
                Box(Modifier.align(Alignment.TopEnd).padding(10.dp)) { CopyButton(text, stringResource(R.string.copy_output)) }
            }
        }
    }
}

/** A file the agent changed, and the way to its diff. */
@Composable
fun FileChangeRow(entry: TimelineEntry, path: String?, added: UInt, removed: UInt, actions: TimelineActions) {
    val c = Fondation.colors
    var open by rememberSaveable(entry.itemId) { mutableStateOf(false) }
    val name = path ?: stringResource(R.string.file_word)
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row(
            Modifier.fillMaxWidth().foldLine(open) { open = !open }.semantics { contentDescription = "$name, +$added -$removed" }.padding(vertical = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
        ) {
            Symbol(Sym.FileChange, 11.5f, tint = c.muted)
            Text(name, Modifier.weight(1f), style = Type.scaled(12, design = FontDesign.Monospaced), color = c.fg, maxLines = 1, overflow = TextOverflow.StartEllipsis)
            DiffCounts(added, removed)
            FoldMark(open, 10, tint = c.tertiary)
        }
        if (open) DetailBox {
            path?.let { SelectableDetail(it, 11.5f, mono = true, color = c.fg) }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                DiffCounts(added, removed, 11.5f)
                path?.let { RowButton(stringResource(R.string.open_diff), { actions.openDiff(it) }) }
            }
        }
    }
}

/** A search or a tool, on one line. */
@Composable
fun ToolRow(line: TimelineToolLine) {
    val c = Fondation.colors
    Row(Modifier.fillMaxWidth().padding(vertical = 2.dp).semantics(mergeDescendants = true) {}, Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Symbol(symbolOf(line.symbol, Sym.Tools), 11, tint = c.tertiary)
        Text(line.text, Modifier.weight(1f, fill = false), style = Type.scaled(12, design = if (line.isSentence) FontDesign.Default else FontDesign.Monospaced), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        line.summary?.let { Text(it, Modifier.weight(1f, fill = false), style = Type.scaled(11.5f), color = c.tertiary, maxLines = 1, overflow = TextOverflow.Ellipsis) }
    }
}

@Composable
fun CheckpointRow(gitRef: String, added: UInt, removed: UInt, rollbackId: String?, actions: TimelineActions) {
    val c = Fondation.colors
    Row(Modifier.fillMaxWidth().padding(vertical = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Symbol(Sym.Flag, 11, tint = c.muted)
        Text(stringResource(R.string.checkpoint, gitRef), Modifier.weight(1f), style = Type.scaled(11.5f, design = FontDesign.Monospaced), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        DiffCounts(added, removed)
        rollbackId?.let { id -> RowButton(stringResource(R.string.rollback), { actions.rollback(id) }, enabled = actions.canAct && !actions.running) }
    }
}

/** A word of the machine: a capsule, that opens when there is more to read. */
@Composable
fun NoticeRow(entry: TimelineEntry, notice: TimelineNotice) {
    val c = Fondation.colors
    val body = notice.body
    var open by rememberSaveable(entry.itemId) { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().padding(vertical = 2.dp), Arrangement.spacedBy(4.dp)) {
        Row(
            (if (body != null) Modifier.foldLine(open) { open = !open } else Modifier).background(c.panel.fg.copy(alpha = 0.04f), CircleShape).border(1.dp, c.panel.hairline, CircleShape).padding(horizontal = 9.dp, vertical = 4.dp),
            Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
        ) {
            Symbol(symbolOf(notice.symbol, Sym.Info), 11, tint = if (notice.warning) c.warning.copy(alpha = 0.85f) else c.panel.textDim)
            Text(notice.label, Modifier.weight(1f, fill = false), style = Type.scaled(12.5f), color = c.panel.textMuted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (body != null) FoldMark(open, 9, down = true)
        }
        if (open && body != null) Box(Modifier.padding(start = 26.dp, end = 8.dp)) { SelectableDetail(body, 12.5f, color = c.panel.textMuted) }
    }
}

/** After /clear: what follows is a new session of the provider. */
@Composable
fun FreshSessionLine() {
    val c = Fondation.colors
    val label = stringResource(R.string.new_session)
    Row(Modifier.fillMaxWidth().padding(vertical = 6.dp).clearAndSetSemantics { contentDescription = label }, Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        HorizontalDivider(Modifier.weight(1f), color = c.muted.copy(alpha = 0.25f))
        Symbol(Sym.Refresh, 11, tint = c.muted)
        Text(label, style = Type.scaled(12, FontWeight.Medium), color = c.muted)
        HorizontalDivider(Modifier.weight(1f), color = c.muted.copy(alpha = 0.25f))
    }
}

@Composable
fun InterruptedRow(message: String?, canRetry: Boolean, actions: TimelineActions) {
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        LifecycleLine(Sym.StopCircle, stringResource(R.string.run_interrupted), message)
        if (canRetry) RowButton(stringResource(R.string.retry), actions::retrySetup, Modifier.testTag("retry-setup"), enabled = actions.canAct)
    }
}
