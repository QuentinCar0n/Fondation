package app.fondation.android.ui.approvals

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.bool
import app.fondation.android.data.objects
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.message.markdown.MarkdownText
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.thread.TimelineActions
import app.fondation.android.ui.thread.rows.rememberFromItem
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.approvalCardState
import uniffi.fondation_client_core.approvalWords
import uniffi.fondation_client_core.requestQuestions
import uniffi.fondation_client_core.singleQuestionAnswer

/** What a question item holds, whatever its shape. */
internal class QuestionItem(val kindJson: String) {
    private val kind = parseObject(kindJson)
    val requestId = kind?.string("request_id")
    val prompt = kind?.string("prompt").orEmpty()
    val options: List<String> = (kind?.get("options") as? JsonArray).orEmpty().mapNotNull { (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content }.distinct()
    val multi = kind?.bool("multi_select") == true
    val answer = kind?.string("answer")
    val answerFiles = kind?.objects("answer_attachments").orEmpty().map { (it.string("filename") ?: "") to (it.string("mime") ?: "") }
    val dismissible = kind?.bool("dismissible") == true
    val questions = requestQuestions(kindJson)
}

/** A question of the agent: one prompt, a form of several, or what was answered. */
@Composable
fun QuestionRequestRow(entry: TimelineEntry, actions: TimelineActions) {
    val item = rememberFromItem(entry, actions) { QuestionItem(it) } ?: return
    when {
        item.questions.isNotEmpty() && item.answer != null -> AnsweredFormCard(item.kindJson)
        item.questions.isNotEmpty() -> QuestionFormRow(entry, item, actions)
        item.answer != null -> AnsweredQuestion(item)
        else -> SingleQuestion(entry, item, actions)
    }
}

@Composable
private fun AnsweredQuestion(item: QuestionItem) = RequestCard(spacing = 6) {
    Text(item.prompt, style = Type.dynamic(15), color = RequestColors.secondaryFg)
    Text(item.answer.orEmpty().ifEmpty { stringResource(R.string.dismissed) }, style = Type.dynamic(16), color = RequestColors.fg)
    item.answerFiles.forEach { (name, mime) ->
        val label = stringResource(R.string.attachment_named, name)
        Row(Modifier.semantics(mergeDescendants = true) { contentDescription = label }, Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            Symbol(if (mime.startsWith("image/")) Sym.Photo else Sym.File, 14, tint = RequestColors.secondaryFg)
            Text(name, style = Type.dynamic(15), color = RequestColors.secondaryFg)
        }
    }
}

@Composable
private fun SingleQuestion(entry: TimelineEntry, item: QuestionItem, actions: TimelineActions) {
    var folded by rememberSaveable(entry.itemId) { mutableStateOf(false) }
    val haptics = rememberHaptics()
    var picked by rememberSaveable(entry.itemId) { mutableStateOf(emptyList<String>()) }
    var typed by rememberSaveable(entry.itemId) { mutableStateOf("") }
    // After the answer: folding the card keeps it.
    if (folded) { FoldedQuestion { folded = false }; return }
    val requests = actions.requests
    val status = requests.status(item.requestId)
    val live = actions.isLive(entry.runId)
    val state = approvalCardState(item.requestId != null, live, actions.canOperate, status.sending)
    val open = state.enabled && actions.canAct
    val uploading = item.requestId?.let { requests.files.uploading(it) } == true
    val answer = remember(picked, typed, item) { singleQuestionAnswer(item.options, item.multi, picked, typed) }
    val send = { text: String ->
        item.requestId?.let { id ->
            val files = if (text.isEmpty()) emptyList() else requests.files.take(id)
            if (!requests.answer(id, text, files) { requests.files.giveBack(id, files) }) requests.files.giveBack(id, files)
        }
        Unit
    }
    RequestCard(Modifier.testTag("fd.question.card").semantics { item.requestId?.let { stateDescription = it } }) {
        state.notice?.let { RequestNote(it, 14) }
        Column(Modifier.padding(top = 4.dp), Arrangement.spacedBy(8.dp)) {
            MarkdownText(item.prompt)
            if (item.multi) RequestNote(stringResource(R.string.select_all_that_apply))
            if (item.options.isNotEmpty()) Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(RequestColors.grouped)) {
                item.options.forEachIndexed { i, option ->
                    if (i > 0) RequestLine()
                    OptionLine(option, option in picked, item.multi, open) {
                        haptics.play(HapticLevel.Select)
                        picked = when {
                            option in picked -> picked - option
                            item.multi -> picked + option
                            else -> listOf(option)
                        }
                    }
                }
            }
            AnswerField(item.requestId, typed, { typed = it }, open, requests.files)
        }
        val fold: @Composable () -> Unit = {
            val label = stringResource(R.string.collapse_input)
            Box(Modifier.size(44.dp).pressable({ folded = true }).background(RequestColors.grouped, CircleShape).semantics { contentDescription = label }, Alignment.Center) {
                Symbol(Sym.ExpandDown, 15, tint = RequestColors.fg)
            }
        }
        val submit: @Composable (Modifier) -> Unit = { m ->
            RequestButton(
                stringResource(R.string.submit_answers), { answer?.let(send) }, m, if (answer != null) RequestTone.Primary else RequestTone.Secondary,
                enabled = open && !uploading && answer != null, busy = status.sending,
            )
        }
        if (stacksControls()) Column(verticalArrangement = Arrangement.spacedBy(8.dp)) { fold(); submit(Modifier) }
        else Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) { fold(); submit(Modifier.weight(1f)) }
        RequestButton(stringResource(R.string.dismiss_without_answering), { send("") }, tone = RequestTone.Text, enabled = open && !uploading)
        if (!actions.canOperate) RequestNote(approvalWords().cannotAnswer, color = RequestColors.tertiaryFg)
        AnswerFailure(status.failure)
    }
}

@Composable
private fun OptionLine(text: String, on: Boolean, multi: Boolean, enabled: Boolean, onPick: () -> Unit) {
    val state = if (multi) stringResource(if (on) R.string.option_checked else R.string.option_unchecked) else null
    val source = remember { androidx.compose.foundation.interaction.MutableInteractionSource() }
    val tap = if (multi) Modifier.toggleable(on, source, null, enabled, Role.Checkbox) { onPick() } else Modifier.selectable(on, source, null, enabled, Role.RadioButton, onPick)
    Row(
        Modifier.fillMaxWidth().heightIn(min = 56.dp).then(tap).semantics { state?.let { stateDescription = it } }.padding(horizontal = 16.dp, vertical = 12.dp),
        Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
        Text(text, Modifier.weight(1f), style = Type.dynamic(16), color = RequestColors.fg)
        Box(Modifier.size(24.dp), Alignment.Center) { if (on) Symbol(Sym.Check, 16, tint = RequestColors.primaryText) }
    }
}

@Composable
private fun FoldedQuestion(onOpen: () -> Unit) = Box(Modifier.fillMaxWidth(), Alignment.Center) {
    val label = stringResource(R.string.expand_input_one)
    Box(Modifier.heightIn(min = 44.dp).pressable(onOpen).semantics(mergeDescendants = true) { contentDescription = label }, Alignment.Center) {
        Row(
            Modifier.heightIn(min = 32.dp).background(RequestColors.card, CircleShape).border(1.dp, RequestColors.border, CircleShape).padding(horizontal = 14.dp),
            Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
        ) {
            Text(stringResource(R.string.one_question), style = Type.dynamic(15, FontWeight.Medium), color = RequestColors.fg)
            Symbol(Sym.ExpandUp, 12, tint = RequestColors.fg)
        }
    }
}
