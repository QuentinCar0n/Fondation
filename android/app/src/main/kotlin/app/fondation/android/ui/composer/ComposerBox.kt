package app.fondation.android.ui.composer

import android.net.Uri
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.background
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.placeCursorAtEnd
import androidx.compose.foundation.text.input.rememberTextFieldState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.data.MediaLoader
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.attachments.AttachmentNotice
import app.fondation.android.ui.attachments.AttachmentStrip
import app.fondation.android.ui.attachments.ContentTextField
import app.fondation.android.ui.attachments.ContextAlerts
import app.fondation.android.ui.attachments.ContextChip
import app.fondation.android.ui.attachments.DraftFile
import app.fondation.android.ui.attachments.dropFiles
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ComposerContextReference
import uniffi.fondation_client_core.ComposerTrigger
import uniffi.fondation_client_core.ComposerTriggerItem
import uniffi.fondation_client_core.applyComposerTrigger
import uniffi.fondation_client_core.composerTrigger
import uniffi.fondation_client_core.newComposerContext
import uniffi.fondation_client_core.phoneTypedCommand
import uniffi.fondation_client_core.triggerMachineId

/** What a composer asks of the screen that holds it. */
class ComposerHost(
    val machine: MachineCatalog, val media: MediaLoader?, val projectId: String?, val onSend: (String?) -> Unit, val onStop: () -> Unit = {}, val onResume: () -> Unit = {},
    val onCommand: (uniffi.fondation_client_core.PhoneCommand) -> Unit, val onModel: () -> Unit, val onOpenFile: (DraftFile) -> Unit, val onOpenContext: (ComposerContextReference) -> Unit,
    val onInstructions: (String) -> Unit, val onContent: (List<Uri>) -> Unit,
)

/**
 * The box a message is written in, for an open thread and for a new chat: what it answers, its
 * context and its files, its text, then its controls. The menu of the word being typed stands over it.
 */
@Composable
fun ComposerBox(
    draft: MessageDraft, host: ComposerHost, facts: SendFacts, plan: ModelPlan, prefs: ModelPrefs, choices: MachineChoices, plus: PlusActions, permission: PermissionChoice?, compaction: CompactionOffer?,
    placeholder: String, label: String, modifier: Modifier = Modifier, focus: FocusRequester? = null, suggestion: String? = null, showsModel: Boolean = true, header: @Composable () -> Unit = {}, trailing: @Composable () -> Unit = {},
) {
    val c = Fondation.colors
    val tablet = LocalTablet.current
    val scope = rememberCoroutineScope()
    val text by draft.text.collectAsStateWithLifecycle()
    val files by draft.files.state.collectAsStateWithLifecycle()
    val contexts by draft.contexts.state.collectAsStateWithLifecycle()
    val field = rememberTextFieldState(text)
    val enterSends = rememberSetting { bool(ComposerKeys.ENTER_SENDS) }
    val skillsInSlash = rememberSetting { bool(ComposerKeys.SKILLS_IN_SLASH) } && prefs.advanced
    val trigger = remember(field.text.toString(), field.selection) { if (field.selection.collapsed) composerTrigger(field.text.toString(), field.selection.end.toUInt()) else null }
    var closed by remember { mutableStateOf<ComposerTrigger?>(null) }
    val menu = trigger?.takeIf { it != closed }
    val data = rememberTriggerData(menu, host.projectId, host.machine)

    fun pick(t: ComposerTrigger, item: ComposerTriggerItem) {
        val machine = triggerMachineId(item.id)
        field.applyTrigger(t, if (machine != null) null else item.insert)
        when {
            machine != null -> choices.machines.firstOrNull { it.environmentId == machine }?.let { draft.contexts.add(newComposerContext("environment").copy(label = it.label, environmentId = machine)) }
            item.insert == null -> phoneTypedCommand(item.title)?.let { host.onCommand(it.command) }
        }
    }

    Column(modifier.fillMaxWidth()) {
        if (menu != null) TriggerMenu(menu, data, choices, skillsInSlash, null, { pick(menu, it) }, host.onInstructions)
        val shape = RoundedCornerShape(if (tablet) 20.dp else 26.dp)
        Column(
            Modifier.testTag("fd.composer").padding(horizontal = 12.dp).padding(top = if (menu == null) 8.dp else 0.dp, bottom = 8.dp).fillMaxWidth()
                .dropFiles(shape) { host.onContent(it) }.background(if (c.dark) c.groupedCard else c.screen, shape).border(1.dp, c.panel.newComposerBorder, shape),
        ) {
            header()
            AttachmentStrip(files, draft.files, host.media, floating = false, host.onOpenFile, contexts = contexts.chips) { ref ->
                ContextChip(ref, { host.onOpenContext(ref) }, copy = draft.contexts::links, onRemove = { draft.contexts.remove(ref.contextId) })
            }
            AttachmentNotice(files.notice, draft.files::dismissNotice)
            val large = LocalDensity.current.fontScale >= 1.5f
            val style = Type.dynamic(if (tablet) 15 else 17)
            ContentTextField(
                text, {}, suggestion?.takeIf { text.isEmpty() } ?: placeholder,
                Modifier.testTag("fd.composer.field").fillMaxWidth().then(focus?.let { Modifier.focusRequester(it) } ?: Modifier).onPreviewKeyEvent { e ->
                    if (e.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                    when {
                        e.key == Key.Escape && menu != null -> { closed = trigger; true }
                        e.key != Key.Enter -> false
                        e.isCtrlPressed || enterSends && !e.isShiftPressed && !e.isAltPressed -> facts.canSend.also { if (it) host.onSend(null) }
                        else -> false
                    }
                }.padding(start = if (tablet) 16.dp else 14.dp, end = if (tablet) 16.dp else 14.dp, top = if (tablet) 14.dp else 13.dp, bottom = if (tablet) 8.dp else 2.dp).heightIn(min = if (tablet) 46.dp else 26.dp),
                maxLines = if (large) 3 else if (tablet) 8 else 6, label = label, style = style, state = field, onContent = host.onContent,
                // A space in the empty field takes the suggested text.
                accept = { typed -> if (typed == " " && suggestion != null && draft.text.value.isEmpty()) suggestion.also { draft.set(it) } else draft.type(typed) },
            )
            if (contexts.checking > 0) Text(stringResource(R.string.copying_context), Modifier.padding(horizontal = 14.dp, vertical = 8.dp), style = Type.scaled(12), color = c.muted)
            if (tablet && permission != null) RiskNote(permission, line = true)
            Row(Modifier.fillMaxWidth().padding(if (tablet) 8.dp else 4.dp), Arrangement.spacedBy(if (tablet) 8.dp else 0.dp), Alignment.CenterVertically) {
                Row(Modifier.weight(1f), verticalAlignment = Alignment.CenterVertically) {
                    PlusButton(plus, tablet, permission, compaction)
                    if (!tablet) {
                        if (showsModel) Box(Modifier.weight(1f, fill = false)) { ModelChip(plan, prefs, choices.marks, false, host.onModel) }
                        if (permission != null) AnimatedVisibility(uniffi.fondation_client_core.permissionMode(permission.mode).isWarning) { RiskNote(permission, line = false) }
                    }
                }
                if (tablet && showsModel) ModelChip(plan, prefs, choices.marks, true, host.onModel)
                trailing()
                SendSlot(facts, host.onSend, host.onStop, host.onResume)
            }
        }
    }
    val tooLarge by draft.pasteTooLarge.collectAsStateWithLifecycle()
    if (tooLarge) InfoAlert(stringResource(R.string.paste_too_large), stringResource(R.string.paste_too_large_detail), draft::dismissPaste)
    ContextAlerts(contexts.problem, draft.contexts::dismissProblem)
    // A text put there by another screen: the cursor goes to its end.
    LaunchedEffect(text) { scope.launch { if (field.text.toString() == text && field.selection == TextRange.Zero && text.isNotEmpty()) field.edit { placeCursorAtEnd() } } }
}

/** Puts the choice in place of the word, the cursor after it. */
private fun TextFieldState.applyTrigger(trigger: ComposerTrigger, insert: String?) {
    val edit = applyComposerTrigger(text.toString(), trigger, insert)
    edit { replace(0, length, edit.text); selection = TextRange(edit.cursor.toInt().coerceIn(0, length)) }
}
