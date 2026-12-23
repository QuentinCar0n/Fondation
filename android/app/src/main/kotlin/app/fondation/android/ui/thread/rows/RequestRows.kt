package app.fondation.android.ui.thread.rows

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.PanelCard
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.message.markdown.MarkdownText
import app.fondation.android.ui.message.markdown.MessageColors
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.HapticMoment
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.thread.TimelineActions
import app.fondation.android.ui.thread.kindJson
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.RequestAction
import uniffi.fondation_client_core.SecretInput
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineProposedPlan
import uniffi.fondation_client_core.approvalCard
import uniffi.fondation_client_core.approvalCardState
import uniffi.fondation_client_core.secretCard
import uniffi.fondation_client_core.secretCardComplete

/** Something of the raw item, read off the main thread, and again at each new version of the item. */
@Composable
fun <T> rememberFromItem(entry: TimelineEntry, actions: TimelineActions, vararg keys: Any?, read: (kindJson: String) -> T?): T? =
    produceState<T?>(null, entry, *keys) { value = withContext(Dispatchers.Default) { kindJson(actions.itemJson(entry.itemId))?.let(read) } }.value

/**
 * The secret an agent asks for. The value goes to the machine and nowhere else: it is not kept
 * here, not even across a rotation, and leaves the fields as soon as it is sent.
 */
@Composable
fun SecretRow(entry: TimelineEntry, actions: TimelineActions) {
    val c = Fondation.colors
    var answered by rememberSaveable(entry.itemId) { mutableStateOf<String?>(null) }
    val card = rememberFromItem(entry, actions, answered) { secretCard(it, answered) } ?: return
    val values = remember(entry.itemId) { mutableStateMapOf<String, String>() }
    var busy by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    val uri = LocalUriHandler.current
    val id = card.requestId
    fun answer(action: RequestAction, outcome: String) {
        if (busy) return
        busy = true
        failure = null
        scope.launch { failure = actions.answerRequest(action); busy = false; if (failure == null) { values.clear(); answered = outcome } }
    }
    val complete = secretCardComplete(card.inputs, values)
    val save = { if (id != null && complete) answer(RequestAction.SecretSave(id, values.toMap()), "saved") }
    PanelCard {
        Column(Modifier.fillMaxWidth().padding(16.dp), Arrangement.spacedBy(12.dp)) {
            Text(card.label, style = Type.scaled(14, FontWeight.Medium), color = c.fg)
            card.reason?.let { SelectionContainer { Text(it, style = Type.scaled(13), color = c.muted) } }
            val status = card.statusText
            if (status != null) Row(Modifier.testTag("secretRequestStatus"), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
                Symbol(when (card.status) { "declined" -> Sym.Close; "cancelled" -> Sym.Clock; else -> Sym.Lock }, 12, tint = c.muted)
                Text(status, style = Type.scaled(12), color = c.muted)
            } else if (id != null) {
                card.pageUrl?.let { url -> CapsuleButton(card.pageButton.orEmpty(), { runCatching { uri.openUri(url) } }, kind = ButtonKind.Secondary, symbol = Sym.OpenOutside, size = 14, horizontal = 14, vertical = 8) }
                card.inputs.forEach { SecretField(it, card.hasFields, values[it.key].orEmpty(), { v -> values[it.key] = v }, save) }
                CapsuleButton(stringResource(R.string.save_securely), save, Modifier.testTag("secretRequestSave"), size = 14, horizontal = 16, vertical = 9, enabled = complete && actions.canAct, busy = busy, readable = true)
                failure?.let { Text(it, style = Type.scaled(12), color = c.danger) }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    Symbol(Sym.Lock, 11, tint = c.muted)
                    Text(card.privacyNote, Modifier.weight(1f), style = Type.scaled(12), color = c.muted)
                    LinkButton(stringResource(R.string.decline), { answer(RequestAction.SecretDecline(id), "declined") }, size = 12, weight = FontWeight.Normal, color = c.muted, enabled = !busy && actions.canAct)
                }
            }
        }
    }
}

@Composable
private fun SecretField(input: SecretInput, labeled: Boolean, value: String, onValue: (String) -> Unit, onDone: () -> Unit) {
    val c = Fondation.colors
    var shown by remember { mutableStateOf(false) }
    val hidden = input.secret && !shown
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (labeled) Text(input.label, style = Type.scaled(12), color = c.muted)
        Row(
            Modifier.fillMaxWidth().border(1.dp, MessageColors.current.ink.copy(alpha = 0.15f), RoundedCornerShape(8.dp)).heightIn(min = 44.dp).padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically,
        ) {
            val style = Type.scaled(13, design = if (input.secret) FontDesign.Monospaced else FontDesign.Default)
            BasicTextField(
                value, onValue, Modifier.weight(1f).testTag("secretField_${input.key.ifEmpty { "value" }}").semantics { contentDescription = input.label }, textStyle = style.copy(color = c.fg), singleLine = true,
                visualTransformation = if (hidden) PasswordVisualTransformation() else VisualTransformation.None,
                // The keyboard neither learns nor suggests what is typed.
                keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = if (input.secret) KeyboardType.Password else KeyboardType.Text, imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { onDone() }), cursorBrush = SolidColor(c.primary),
                decorationBox = { field -> Box { if (value.isEmpty()) Text(input.placeholder, style = style, color = c.muted); field() } },
            )
            if (input.secret) SymbolButton(if (shown) Sym.EyeOff else Sym.Eye, stringResource(R.string.show_named, input.label), { shown = !shown }, size = 12, box = 32, tint = c.muted)
        }
    }
}

/**
 * The plain card of an approval, until the approvals area draws its own. A decision this app does
 * not know is never sent: only the two buttons answer, with the words of the core.
 */
@Composable
fun ApprovalRow(entry: TimelineEntry, requestId: String?, actions: TimelineActions) {
    val c = Fondation.colors
    val haptics = rememberHaptics()
    val card = rememberFromItem(entry, actions) { approvalCard(it, false, true) } ?: return
    if (!card.pending) { LifecycleLine(symbolOf(card.outcome.symbol, Sym.Check), card.outcome.word + card.action); return }
    val sending = requestId != null && requestId in actions.answering
    val state = approvalCardState(requestId != null, actions.canAct || sending, actions.canAct || sending, sending)
    PanelCard(Modifier.testTag("fd.approval.card")) {
        Column(Modifier.fillMaxWidth().padding(14.dp), Arrangement.spacedBy(8.dp)) {
            Text(card.summary.headline, style = Type.dynamic(15), color = c.fg)
            card.command?.let { SelectionContainer { Text(it, style = Type.dynamic(13, design = FontDesign.Monospaced), color = c.fg) } }
            card.details.forEach { Text(it, style = Type.scaled(12), color = c.muted) }
            state.notice?.let { Text(it, style = Type.scaled(12), color = c.muted) }
            if (requestId != null) Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                CapsuleButton(stringResource(R.string.allow), { haptics.play(HapticMoment.Approve); actions.approve(requestId, true) }, size = 15, enabled = state.enabled, readable = true)
                CapsuleButton(stringResource(R.string.deny), { haptics.play(HapticMoment.Decline); actions.approve(requestId, false) }, kind = ButtonKind.Secondary, size = 15, enabled = state.enabled)
            }
            state.footnote?.let { Text(it, style = Type.scaled(12), color = c.muted) }
        }
    }
}

/** The plain card of a question, until the approvals area draws its own. */
@Composable
fun QuestionRow(entry: TimelineEntry, requestId: String?, actions: TimelineActions) {
    val c = Fondation.colors
    val question = rememberFromItem(entry, actions) { app.fondation.android.data.parseObject(it) } ?: return
    val prompt = with(app.fondation.android.data.QuestionFields) { question.prompt() }
    val answer = with(app.fondation.android.data.QuestionFields) { question.answer() }
    var text by rememberSaveable(entry.itemId) { mutableStateOf("") }
    PanelCard {
        Column(Modifier.fillMaxWidth().padding(14.dp), Arrangement.spacedBy(8.dp)) {
            Text(prompt, style = Type.dynamic(15), color = c.fg)
            if (answer != null) Text(answer, style = Type.dynamic(15), color = c.muted)
            else if (requestId != null) {
                val label = stringResource(R.string.your_answer)
                BasicTextField(
                    text, { text = it }, Modifier.fillMaxWidth().border(1.dp, MessageColors.current.ink.copy(alpha = 0.15f), RoundedCornerShape(8.dp)).padding(12.dp).semantics { contentDescription = label },
                    enabled = actions.canAct, textStyle = Type.dynamic(15).copy(color = c.fg), cursorBrush = SolidColor(c.primary),
                    decorationBox = { field -> Box { if (text.isEmpty()) Text(label, style = Type.dynamic(15), color = c.muted); field() } },
                )
                CapsuleButton(stringResource(R.string.answer), { actions.answer(requestId, text) }, size = 15, enabled = actions.canAct && text.isNotBlank(), busy = requestId in actions.answering, readable = true)
            }
        }
    }
}

/** A plan to approve, to read. Its buttons come with the approvals area. */
@Composable
fun ProposedPlanRow(plan: TimelineProposedPlan) {
    val c = Fondation.colors
    PanelCard(Modifier.testTag("fd.proposed.plan")) {
        Column(Modifier.fillMaxWidth().padding(14.dp), Arrangement.spacedBy(10.dp)) {
            Text(plan.heading, style = Type.dynamic(17, FontWeight.SemiBold), color = c.fg)
            MarkdownText(plan.body)
            plan.decisionLabel?.let { Text(it, style = Type.scaled(12), color = c.muted) }
        }
    }
}

/** A card another area draws: its name, so that nothing the agent asks stays hidden. */
@Composable
fun WaitingCard(text: String) {
    PanelCard { Text(text, Modifier.padding(14.dp), style = Type.dynamic(15), color = Fondation.colors.fg) }
}
