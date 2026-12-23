package app.fondation.android.ui.approvals

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticMoment
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.thread.rows.symbolOf
import uniffi.fondation_client_core.ApprovalChoice
import uniffi.fondation_client_core.ApprovalScope
import uniffi.fondation_client_core.ApprovalSubject
import uniffi.fondation_client_core.ApprovalVerb
import uniffi.fondation_client_core.approvalChoices
import uniffi.fondation_client_core.approvalWords

/** "..." then "Not now" then "Allow", under the thumb. One under the other at the large text sizes. */
@Composable
fun ApprovalButtons(
    subject: ApprovalSubject, appName: String?, allowsNote: Boolean, enabled: Boolean, onAnswer: (ApprovalVerb, String?) -> Unit, modifier: Modifier = Modifier,
) {
    val haptics = rememberHaptics()
    val choices = remember(subject, appName, allowsNote) { approvalChoices(subject, appName, allowsNote) }
    var noting by rememberSaveable { mutableStateOf(false) }
    val answer = { choice: ApprovalChoice, note: String? ->
        haptics.play(if (choice.scope == ApprovalScope.DECLINE) HapticMoment.Decline else HapticMoment.Approve)
        onAnswer(choice.verb, note)
    }
    val pick = { choice: ApprovalChoice -> if (choice.verb == ApprovalVerb.DECLINE_WITH_NOTE) noting = true else answer(choice, null) }
    val dim = modifier.fillMaxWidth().alpha(if (enabled) 1f else 0.5f)
    if (stacksControls()) Column(dim, Arrangement.spacedBy(8.dp)) {
        choices.buttons.reversed().forEach { VerbButton(it, enabled, Modifier.fillMaxWidth()) { answer(it, null) } }
        MoreMenu(choices.more, enabled, stacked = true, pick)
    } else Row(dim, Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        MoreMenu(choices.more, enabled, stacked = false, pick)
        choices.buttons.forEach { VerbButton(it, enabled, Modifier.weight(1f)) { answer(it, null) } }
    }
    if (noting) NoteDialog({ noting = false }) { note -> choices.more.firstOrNull { it.verb == ApprovalVerb.DECLINE_WITH_NOTE }?.let { answer(it, note) } }
}

@Composable
private fun VerbButton(choice: ApprovalChoice, enabled: Boolean, modifier: Modifier, onClick: () -> Unit) {
    val c = Fondation.colors
    val primary = choice.verb == ApprovalVerb.ALLOW
    Box(
        modifier.testTag(if (primary) "fd.approval.approve" else "fd.approval.decline").heightIn(min = 44.dp)
            .pressable(onClick, label = choice.hint, enabled = enabled, pressedScale = 1f, pressedAlpha = 0.7f)
            .background(if (primary) c.primary else quietFill(), CircleShape).padding(horizontal = 14.dp, vertical = 8.dp),
        Alignment.Center,
    ) { Text(choice.title, style = Type.dynamic(15, if (primary) FontWeight.SemiBold else FontWeight.Medium), color = if (primary) c.onPrimary else c.panel.fg, maxLines = 1) }
}

@Composable
private fun quietFill() = Fondation.colors.overlay.copy(alpha = if (Fondation.colors.dark) 0.10f else 0.06f)

@Composable
private fun MoreMenu(more: List<ApprovalChoice>, enabled: Boolean, stacked: Boolean, pick: (ApprovalChoice) -> Unit) {
    val c = Fondation.colors
    var open by remember { mutableStateOf(false) }
    val label = approvalWords().moreOptions
    Box(if (stacked) Modifier.fillMaxWidth() else Modifier) {
        val shape = Modifier.testTag("fd.approval.more").pressable({ open = true }, label = stringResource(R.string.more_options_hint), enabled = enabled, pressedScale = 1f, pressedAlpha = 0.7f)
            .semantics { contentDescription = label }.background(quietFill(), CircleShape)
        if (stacked) Box(shape.fillMaxWidth().heightIn(min = 44.dp).padding(8.dp), Alignment.Center) { Text(label, style = Type.dynamic(15, FontWeight.Medium), color = c.panel.fg) }
        else Box(shape.size(44.dp), Alignment.Center) { Symbol(Sym.More, 15, tint = c.panel.fg) }
        DropdownMenu(open, { open = false }, containerColor = c.popover) {
            more.forEach { choice ->
                val ink = if (choice.scope == ApprovalScope.DECLINE) c.danger else c.fg
                DropdownMenuItem(
                    { Text(choice.title, style = Type.dynamic(16), color = ink) }, { open = false; pick(choice) },
                    leadingIcon = { Symbol(symbolOf(choice.symbol, Sym.Check), 16, tint = ink) },
                )
            }
        }
    }
}

@Composable
private fun NoteDialog(onClose: () -> Unit, onSend: (String) -> Unit) {
    val c = Fondation.colors
    val words = approvalWords()
    var note by rememberSaveable { mutableStateOf("") }
    AlertDialog(
        onDismissRequest = onClose,
        title = { Text(words.noteTitle, style = DataType.headline) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(words.notePrompt, style = DataType.subheadline, color = c.muted)
                OutlinedTextField(
                    note, { note = it }, Modifier.fillMaxWidth().testTag("fd.approval.note"), placeholder = { Text(words.notePlaceholder) },
                    keyboardOptions = KeyboardOptions(KeyboardCapitalization.Sentences), textStyle = Type.dynamic(16),
                )
            }
        },
        containerColor = c.popover, titleContentColor = c.fg,
        confirmButton = { TextButton({ onClose(); onSend(note) }) { Text(words.noteSend, color = c.danger) } },
        dismissButton = { TextButton(onClose) { Text(words.cancel, color = c.primary) } },
    )
}
