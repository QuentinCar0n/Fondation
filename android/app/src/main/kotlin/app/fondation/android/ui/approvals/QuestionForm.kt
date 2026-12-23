package app.fondation.android.ui.approvals

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.isTraversalGroup
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.message.markdown.rememberInlineMarkdown
import app.fondation.android.ui.message.markdown.rememberMessageStyle
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.TimelineActions
import uniffi.fondation_client_core.QuestionOptionView
import uniffi.fondation_client_core.QuestionView
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.UserInputDraft
import uniffi.fondation_client_core.UserInputQuestion
import uniffi.fondation_client_core.approvalCardState
import uniffi.fondation_client_core.approvalWords
import uniffi.fondation_client_core.nextQuestion
import uniffi.fondation_client_core.questionForm
import uniffi.fondation_client_core.setQuestionText
import uniffi.fondation_client_core.toggleQuestionOption

private val DraftsSaver = listSaver<Map<String, UserInputDraft>, Any>(
    save = { drafts -> drafts.flatMap { (id, d) -> listOf(id, d.custom ?: "", d.custom != null, ArrayList(d.selected)) } },
    restore = { list ->
        list.chunked(4).associate { (id, custom, hasCustom, selected) ->
            @Suppress("UNCHECKED_CAST")
            id as String to UserInputDraft(selected as List<String>, (custom as String).takeIf { hasCustom as Boolean })
        }
    },
)

/** Several questions at once: all of them on one card, a strip that says how far the user is. */
@Composable
internal fun QuestionFormRow(entry: TimelineEntry, item: QuestionItem, actions: TimelineActions) {
    val questions = item.questions
    var folded by rememberSaveable(entry.itemId) { mutableStateOf(false) }
    var drafts by rememberSaveable(entry.itemId, stateSaver = DraftsSaver) { mutableStateOf(emptyMap()) }
    var active by rememberSaveable(entry.itemId) { mutableIntStateOf(0) }
    val haptics = rememberHaptics()
    val requests = actions.requests
    val status = requests.status(item.requestId)
    val state = approvalCardState(item.requestId != null, actions.isLive(entry.runId), actions.canOperate, status.sending)
    val open = state.enabled && actions.canAct
    val stop: @Composable () -> Unit = { StopRun(actions.canOperate && actions.canAct) { item.requestId?.let(requests::stopRun) } }
    if (folded) { FoldedForm(questions.size, stop) { folded = false }; return }
    val form = remember(questions, drafts) { questionForm(questions, drafts) }
    fun next(from: Int, with: Map<String, UserInputDraft>) { nextQuestion(questions, with, from.toUInt())?.let { active = it.toInt() } }

    RequestCard(Modifier.testTag("fd.question.card").semantics { item.requestId?.let { stateDescription = it } }, spacing = 12) {
        state.notice?.let { RequestNote(it, 14) }
        FormHeader(questions.size, stop) { folded = true }
        Column(verticalArrangement = Arrangement.spacedBy(20.dp)) {
            form.progress?.let { Progress(form.questions, active, it) }
            questions.forEachIndexed { i, q ->
                Section(
                    i, q, form.questions[i], drafts[q.id], open,
                    onPick = { value ->
                        haptics.play(HapticLevel.Select)
                        active = i
                        drafts = drafts + (q.id to toggleQuestionOption(q, drafts[q.id], value))
                        if (!q.multiSelect) next(i, drafts)
                    },
                    onText = { active = i; drafts = drafts + (q.id to setQuestionText(q, drafts[q.id], it)) },
                    onDone = { next(i, drafts) },
                )
                if (i < questions.lastIndex) Box(Modifier.fillMaxWidth().height(1.dp).background(Fondation.colors.panel.hairline))
            }
            status.failure?.let { AnswerFailure(it) }
            Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(10.dp), Alignment.CenterVertically) {
                if (item.dismissible) FormButton(stringResource(R.string.skip), stringResource(R.string.skip_questions), false, open, false, Modifier) { item.requestId?.let(requests::dismissForm) }
                FormButton(form.submitLabel, form.submitAccessibilityLabel, true, open && form.canSubmit, status.sending, Modifier.weight(1f)) {
                    haptics.play(HapticLevel.Success)
                    item.requestId?.let { requests.answerForm(it, questions, drafts) }
                }
            }
        }
        if (!actions.canOperate) RequestNote(approvalWords().cannotAnswer, 12, RequestColors.tertiaryFg)
    }
}

@Composable
private fun FormHeader(count: Int, stop: @Composable () -> Unit, onFold: () -> Unit) {
    val fold = stringResource(R.string.collapse_input)
    Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp)) {
        Row(Modifier.weight(1f).pressable(onFold, pressedScale = 1f, pressedAlpha = 0.7f).semantics(mergeDescendants = true) { contentDescription = fold }, Arrangement.spacedBy(8.dp)) {
            Column(Modifier.weight(1f), Arrangement.spacedBy(6.dp)) {
                Text(stringResource(R.string.user_input_needed), style = Type.dynamic(11, FontWeight.Bold).copy(letterSpacing = 0.1.em), color = RequestColors.secondaryFg)
                Text(if (count > 1) stringResource(R.string.questions_for_you, count) else stringResource(R.string.question_for_you), style = Type.dynamic(17, FontWeight.SemiBold), color = RequestColors.fg)
            }
            Box(Modifier.size(32.dp).background(RequestColors.grouped, CircleShape), Alignment.Center) { Symbol(Sym.ExpandDown, 13, tint = RequestColors.secondaryFg) }
        }
        stop()
    }
}

@Composable
private fun FoldedForm(count: Int, stop: @Composable () -> Unit, onOpen: () -> Unit) {
    val counted = pluralStringResource(R.plurals.question_count, count, count)
    val label = stringResource(R.string.expand_input, counted)
    Row(
        Modifier.fillMaxWidth().background(RequestColors.card, CircleShape).border(1.dp, RequestColors.border, CircleShape).padding(start = 14.dp, end = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
        Row(Modifier.weight(1f).heightIn(min = 44.dp).pressable(onOpen, pressedScale = 1f).semantics(mergeDescendants = true) { contentDescription = label }, Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
            Text(stringResource(R.string.user_input_needed), style = Type.dynamic(11, FontWeight.Bold).copy(letterSpacing = 0.1.em), color = RequestColors.secondaryFg)
            Text(counted, Modifier.weight(1f), style = Type.dynamic(13), color = RequestColors.fg)
            Symbol(Sym.ExpandUp, 12, tint = RequestColors.secondaryFg)
        }
        stop()
    }
}

@Composable
private fun StopRun(enabled: Boolean, onStop: () -> Unit) {
    val label = stringResource(R.string.stop)
    Box(Modifier.testTag("fd.question.stop").size(40.dp).alpha(if (enabled) 1f else 0.5f).pressable(onStop, enabled = enabled).semantics { contentDescription = label }, Alignment.Center) {
        Box(Modifier.size(32.dp).background(RequestColors.danger, CircleShape), Alignment.Center) { Symbol(Sym.Stop, 12, tint = RequestColors.dangerFg) }
    }
}

@Composable
private fun Progress(questions: List<QuestionView>, active: Int, text: String) {
    val c = Fondation.colors
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Row(Modifier.clearAndSetSemantics {}, Arrangement.spacedBy(4.dp)) {
            questions.forEachIndexed { i, q ->
                Box(Modifier.size(if (i == active) 18.dp else 8.dp, 4.dp).background(if (q.answered) c.primary else c.panel.fg.copy(alpha = if (i == active) 0.35f else 0.12f), CircleShape))
            }
        }
        Text(text, style = Type.dynamic(13).tabular(), color = c.panel.fgMuted)
    }
}

@Composable
private fun Section(
    index: Int, q: UserInputQuestion, view: QuestionView, draft: UserInputDraft?, enabled: Boolean, onPick: (String) -> Unit, onText: (String) -> Unit, onDone: () -> Unit,
) {
    val c = Fondation.colors
    val name = q.header.ifEmpty { stringResource(R.string.question_number, index + 1) }
    Column(Modifier.semantics { isTraversalGroup = true; contentDescription = name }, Arrangement.spacedBy(10.dp)) {
        Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            if (q.header.isNotEmpty()) HeaderChip(q.header)
            val least = q.minSelections ?: 1
            if (q.multiSelect && q.options.isNotEmpty()) {
                Text(if (least > 1) stringResource(R.string.select_at_least, least) else stringResource(R.string.select_all_that_apply), style = Type.dynamic(13), color = c.panel.fgMuted)
            }
            Box(Modifier.weight(1f))
            if (view.answered) Symbol(Sym.CheckCircleFilled, 13, tint = c.primary, label = stringResource(R.string.answered))
        }
        SelectionContainer { Text(rememberInlineMarkdown(q.question, rememberMessageStyle()), style = Type.dynamic(17, FontWeight.SemiBold), color = c.panel.fg) }
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) { view.options.forEach { OptionCard(it, q.multiSelect, enabled) { onPick(it.value) } } }
        view.options.firstOrNull { it.selected && it.preview != null }?.preview?.let { OptionPreview(it) }
        if (view.allowsCustom) OtherField(q, draft, enabled, onText, onDone)
    }
}

@Composable
internal fun HeaderChip(text: String) {
    val c = Fondation.colors
    Text(
        text.uppercase(), Modifier.background(c.primary.copy(alpha = 0.12f), CircleShape).padding(horizontal = 8.dp, vertical = 3.dp),
        style = Type.dynamic(11, FontWeight.Bold).copy(letterSpacing = 0.07.em), color = c.primary, maxLines = 1,
    )
}

@Composable
private fun OptionCard(option: QuestionOptionView, multi: Boolean, enabled: Boolean, onPick: () -> Unit) {
    val c = Fondation.colors
    val on = option.selected
    val shape = RoundedCornerShape(14.dp)
    val state = if (multi) stringResource(if (on) R.string.option_checked else R.string.option_unchecked) else null
    val spoken = option.description?.let { "${option.label}, $it" } ?: option.label
    val source = remember { MutableInteractionSource() }
    val tap = if (multi) Modifier.toggleable(on, source, null, enabled, Role.Checkbox) { onPick() } else Modifier.selectable(on, source, null, enabled, Role.RadioButton, onPick)
    Row(
        Modifier.fillMaxWidth().heightIn(min = 48.dp).clip(shape).then(tap).semantics { contentDescription = spoken; state?.let { stateDescription = it } }
            .background(if (on) c.primary.copy(alpha = 0.12f) else c.panel.pill.copy(alpha = c.panel.pill.alpha * 0.55f)).border(1.dp, if (on) c.primary.copy(alpha = 0.7f) else c.panel.border, shape)
            .padding(horizontal = 14.dp, vertical = 12.dp),
        Arrangement.spacedBy(12.dp),
    ) {
        ChoiceMark(multi, on)
        Column(Modifier.weight(1f).clearAndSetSemantics {}, Arrangement.spacedBy(2.dp)) {
            Text(option.label, style = Type.dynamic(16, FontWeight.SemiBold), color = c.panel.fg.copy(alpha = if (on) 1f else 0.85f))
            option.description?.let { Text(it, style = Type.dynamic(15), color = c.panel.fgMuted) }
        }
        if (option.preview != null) Symbol(Sym.Eye, 13, Modifier.padding(top = 3.dp), c.panel.fgMuted, stringResource(R.string.has_preview))
    }
}

@Composable
private fun ChoiceMark(multi: Boolean, on: Boolean) {
    val c = Fondation.colors
    val line = if (on) c.primary else c.panel.fg.copy(alpha = 0.4f)
    val shape = if (multi) RoundedCornerShape(5.dp) else CircleShape
    Box(Modifier.padding(top = 2.dp).size(20.dp).background(if (on && multi) c.primary else Color.Transparent, shape).border(1.2.dp, line, shape), Alignment.Center) {
        if (on && multi) Symbol(Sym.Check, 11, tint = Color.White)
        if (on && !multi) Box(Modifier.size(10.dp).background(c.primary, CircleShape))
    }
}

@Composable
private fun OptionPreview(text: String) {
    val c = Fondation.colors
    val shape = RoundedCornerShape(12.dp)
    Column(Modifier.fillMaxWidth().background(c.panel.code, shape).border(1.dp, c.panel.border, shape).padding(12.dp), Arrangement.spacedBy(4.dp)) {
        Text(stringResource(R.string.preview), style = Type.dynamic(12, FontWeight.SemiBold), color = c.panel.fgMuted)
        SelectionContainer { Text(text, style = Type.dynamic(13, design = FontDesign.Monospaced), color = c.panel.fg.copy(alpha = 0.9f)) }
    }
}

@Composable
private fun OtherField(q: UserInputQuestion, draft: UserInputDraft?, enabled: Boolean, onText: (String) -> Unit, onDone: () -> Unit) {
    val c = Fondation.colors
    val text = draft?.custom ?: q.initialAnswer.orEmpty()
    val typed = text.isNotBlank()
    val shape = RoundedCornerShape(14.dp)
    val alone = q.options.isEmpty()
    val placeholder = stringResource(if (alone) R.string.your_answer else R.string.other_option)
    val label = stringResource(if (alone) R.string.your_answer else R.string.other_answer)
    val style = Type.dynamic(16)
    Row(
        Modifier.fillMaxWidth().heightIn(min = 48.dp).background(c.panel.pill.copy(alpha = c.panel.pill.alpha * 0.55f), shape).border(1.dp, if (typed) c.primary.copy(alpha = 0.7f) else c.panel.border, shape)
            .padding(horizontal = 14.dp, vertical = 12.dp),
        Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.width(22.dp), Alignment.Center) { Symbol(Sym.Edit, 16, tint = if (typed) c.primary else c.panel.fgMuted) }
        BasicTextField(
            text, onText, Modifier.weight(1f).testTag("fd.question.other").semantics { contentDescription = label }, enabled = enabled, textStyle = style.copy(color = c.panel.fg), maxLines = 4,
            keyboardOptions = KeyboardOptions(KeyboardCapitalization.Sentences, imeAction = ImeAction.Default), keyboardActions = KeyboardActions(onDone = { onDone() }), cursorBrush = SolidColor(c.primary),
            decorationBox = { field -> Box { if (text.isEmpty()) Text(placeholder, style = style, color = c.muted); field() } },
        )
    }
}

@Composable
private fun FormButton(text: String, spoken: String, prominent: Boolean, enabled: Boolean, busy: Boolean, modifier: Modifier, onClick: () -> Unit) {
    val c = Fondation.colors
    val ink = if (prominent) c.onPrimary else c.panel.fg
    Row(
        modifier.heightIn(min = 44.dp).alpha(if (enabled || busy) 1f else 0.5f).pressable(onClick, enabled = enabled, pressedScale = 1f, pressedAlpha = 0.7f)
            .background(if (prominent) c.primary else c.overlay.copy(alpha = if (c.dark) 0.10f else 0.06f), CircleShape).semantics { contentDescription = spoken }.padding(horizontal = 20.dp, vertical = 8.dp),
        Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally), Alignment.CenterVertically,
    ) {
        if (busy) app.fondation.android.ui.components.Spinner(size = 16, color = ink)
        Text(text, style = Type.dynamic(17, if (prominent) FontWeight.SemiBold else FontWeight.Normal), color = ink)
    }
}
