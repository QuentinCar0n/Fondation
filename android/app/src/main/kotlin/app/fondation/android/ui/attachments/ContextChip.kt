package app.fondation.android.ui.attachments

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.FondationSheet
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.SheetSize
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.rgb
import app.fondation.android.ui.thread.TimelineActions
import uniffi.fondation_client_core.ComposerContextReference
import uniffi.fondation_client_core.composerContextInfo

private fun symbol(kind: String?): Sym = when (kind) {
    "terminal" -> Sym.Terminal
    "review-comment" -> Sym.Note
    "thread" -> Sym.Chats
    "skill" -> Sym.Sparkles
    "mention" -> Sym.FileText
    "environment" -> Sym.Computer
    "element", "preview-annotation" -> Sym.Pointer
    "image" -> Sym.Photo
    "file" -> Sym.Attach
    else -> Sym.UnknownKind
}

/** A piece of context of a message. [copy]: what "Copy context" puts on the clipboard, else its own link. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun ContextChip(ref: ComposerContextReference, onOpen: () -> Unit, copy: (() -> String)? = null, onRemove: (() -> Unit)? = null) {
    val c = Fondation.colors
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val haptics = rememberHaptics()
    var menu by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val record = ref.record
    val ink = if (ref.available) c.muted else rgb(0xFF9500)
    val spoken = if (ref.available) ref.label else stringResource(R.string.context_named_unavailable, ref.label)
    val hint = stringResource(R.string.opens_context)
    Row(verticalAlignment = Alignment.CenterVertically) {
        Box {
            Row(
                Modifier.testTag("fd.context").heightIn(min = 40.dp).combinedClickable(remember { MutableInteractionSource() }, null, onClickLabel = hint, onLongClick = { menu = true }, onClick = onOpen).semantics(mergeDescendants = true) { contentDescription = spoken },
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Row(Modifier.background(c.overlay.copy(alpha = 0.08f), RoundedCornerShape(6.dp)).padding(horizontal = 8.dp, vertical = 4.dp), Arrangement.spacedBy(5.dp), Alignment.CenterVertically) {
                    Symbol(if (ref.available) symbol(record?.kind) else Sym.Warning, 11, tint = ink)
                    Text(ref.label, Modifier.widthIn(max = 220.dp), style = Type.scaled(12), color = ink, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
            DropdownMenu(menu, { menu = false }, containerColor = c.popover) {
                Text(record?.let { ref.label } ?: stringResource(R.string.context_unavailable), Modifier.padding(horizontal = 12.dp, vertical = 6.dp), style = Type.dynamic(13), color = c.muted)
                if (copy == null) DropdownMenuItem({ Text(stringResource(R.string.open_context), style = Type.dynamic(16), color = c.fg) }, { menu = false; onOpen() }, leadingIcon = { Symbol(Sym.OpenOutside, 16, tint = c.fg) })
                DropdownMenuItem({ Text(stringResource(R.string.copy_context), style = Type.dynamic(16), color = c.fg) }, {
                    menu = false
                    val text = copy?.invoke() ?: composerContextInfo(record!!).link
                    if (runCatching { clipboard.setText(AnnotatedString(text)); clipboard.getText()?.text == text }.getOrDefault(false)) haptics.play(HapticLevel.Success) else failed = true
                }, Modifier.alpha(if (copy != null || record != null) 1f else 0.4f), enabled = copy != null || record != null, leadingIcon = { Symbol(Sym.Copy, 16, tint = c.fg) })
            }
        }
        onRemove?.let { SymbolButton(Sym.Close, record?.let { r -> stringResource(R.string.remove_named, composerContextInfo(r).label) } ?: stringResource(R.string.remove_context), it, size = 12, box = 28, tint = c.muted) }
    }
    if (failed) InfoAlert(stringResource(R.string.context_not_copied), stringResource(R.string.context_not_copied_detail)) { failed = false }
}

/** The context of a sent message, on one line when it fits. A tap opens it, to read. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun SentContexts(refs: List<ComposerContextReference>, actions: TimelineActions) {
    var opened by remember { mutableStateOf<ComposerContextReference?>(null) }
    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) { refs.forEach { ContextChip(it, { opened = it }) } }
    opened?.let { ref ->
        FondationSheet({ opened = null }, size = SheetSize.Medium) {
            ContextSheet(ref, ContextActions(actions.canAct, actions.requests.media, actions::openThread, actions::openFile, skillPath = { name -> actions.skills.firstOrNull { it.name == name }?.path?.ifEmpty { null } })) { opened = null }
        }
    }
}

/** Why a paste of context did not go as asked. */
@Composable
fun ContextAlerts(problem: ContextProblem?, onDismiss: () -> Unit) {
    val (title, text) = when (problem) {
        null -> return
        ContextProblem.Full -> stringResource(R.string.context_not_pasted) to stringResource(R.string.context_full)
        ContextProblem.TooMany -> stringResource(R.string.too_many_context) to stringResource(R.string.too_many_context_detail)
        ContextProblem.Empty -> stringResource(R.string.context_not_pasted) to stringResource(R.string.context_copy_again)
        is ContextProblem.Partly -> stringResource(R.string.some_context_unavailable) to buildList {
            if (problem.files) add(stringResource(R.string.context_files_lost))
            if (problem.threads.isNotEmpty()) add(stringResource(if (problem.threads.size == 1) R.string.context_thread_elsewhere else R.string.context_threads_elsewhere, problem.threads.joinToString("\", \"")))
            add(stringResource(R.string.context_marked_unavailable))
        }.joinToString("\n\n")
    }
    InfoAlert(title, text, onDismiss)
}
