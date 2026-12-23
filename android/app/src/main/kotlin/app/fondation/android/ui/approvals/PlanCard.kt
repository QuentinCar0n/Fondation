package app.fondation.android.ui.approvals

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.message.markdown.MarkdownText
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.thread.TimelineActions
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineProposedPlan

private const val DEFAULT_PATH = "plan.md"

/** A plan the agent proposes: to read, to copy, to save in the folder of the thread. */
@Composable
fun ProposedPlanCard(entry: TimelineEntry, plan: TimelineProposedPlan, actions: TimelineActions) {
    val scope = rememberCoroutineScope()
    var path by rememberSaveable(entry.itemId) { mutableStateOf(DEFAULT_PATH) }
    var asking by rememberSaveable(entry.itemId) { mutableStateOf(false) }
    var saving by remember { mutableStateOf(false) }
    var result by remember { mutableStateOf<Pair<Int, String>?>(null) }
    RequestCard(Modifier.testTag("fd.plan.card").padding(bottom = 12.dp), spacing = 12) {
        Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
            Text(plan.heading, Modifier.weight(1f).semantics { heading() }, style = Type.dynamic(16, FontWeight.Bold), color = RequestColors.fg)
            CopyPlan(plan.copied)
        }
        MarkdownText(plan.body)
        RequestButton(stringResource(if (saving) R.string.saving_dots else R.string.save_to_workspace), { asking = true }, enabled = !saving && actions.requests.projectId != null, fullWidth = false, outlined = true)
    }
    if (asking) SavePlan(path, { asking = false }) { typed ->
        val clean = typed.trim()
        if (clean.isEmpty()) result = R.string.enter_workspace_path to ""
        else {
            path = clean
            saving = true
            scope.launch {
                val failure = actions.requests.saveFile(clean, plan.copied)
                saving = false
                result = if (failure == null) R.string.plan_saved to clean else R.string.plan_not_saved to failure
            }
        }
    }
    result?.let { (title, message) -> InfoAlert(stringResource(title), message.ifEmpty { null }) { result = null } }
}

@Composable
private fun CopyPlan(text: String) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val haptics = rememberHaptics()
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(1_200); copied = false } }
    val label = stringResource(if (copied) R.string.copied else R.string.copy_plan)
    Box(
        Modifier.size(44.dp).pressable({ clipboard.setText(AnnotatedString(text)); haptics.play(HapticLevel.Success); copied = true }).semantics { contentDescription = label }, Alignment.Center,
    ) { Symbol(if (copied) Sym.Check else Sym.Copy, 14, tint = RequestColors.secondaryFg) }
}

@Composable
private fun SavePlan(initial: String, onClose: () -> Unit, onSave: (String) -> Unit) {
    val c = Fondation.colors
    var path by rememberSaveable { mutableStateOf(initial) }
    AlertDialog(
        onDismissRequest = onClose, containerColor = c.popover, titleContentColor = c.fg,
        title = { Text(stringResource(R.string.save_plan_title), style = DataType.headline) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(stringResource(R.string.save_plan_detail), style = DataType.subheadline, color = c.muted)
                OutlinedTextField(
                    path, { path = it }, Modifier.fillMaxWidth().testTag("fd.plan.path"), placeholder = { Text(DEFAULT_PATH) }, singleLine = true, textStyle = Type.dynamic(16),
                    keyboardOptions = KeyboardOptions(KeyboardCapitalization.None, false, KeyboardType.Uri, ImeAction.Done),
                )
            }
        },
        confirmButton = { TextButton({ onClose(); onSave(path) }) { Text(stringResource(R.string.save), color = c.primary) } },
        dismissButton = { TextButton(onClose) { Text(stringResource(R.string.cancel), color = c.primary) } },
    )
}
