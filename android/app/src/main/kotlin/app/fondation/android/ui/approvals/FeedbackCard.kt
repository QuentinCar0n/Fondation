package app.fondation.android.ui.approvals

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.FondationSwitch
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.TimelineActions
import app.fondation.android.ui.thread.rows.FoldMark
import app.fondation.android.ui.thread.rows.foldLine
import app.fondation.android.ui.thread.rows.rememberFromItem
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.FeedbackCard
import uniffi.fondation_client_core.FeedbackField
import uniffi.fondation_client_core.FeedbackTrace
import uniffi.fondation_client_core.RequestAction
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.feedbackCard

/** The agent asks to send a report to the team: everything that would leave is on the card. */
@Composable
fun FeedbackRow(entry: TimelineEntry, actions: TimelineActions) {
    val card = rememberFromItem(entry, actions) { feedbackCard(it) } ?: return
    val answered = card.answered
    if (answered != null) AnsweredReport(entry, card, answered) else PendingReport(entry, card, actions)
}

/** The one line of a request that was answered. */
@Composable
internal fun AnsweredLine(symbol: Sym, text: String, modifier: Modifier = Modifier, trailing: @Composable () -> Unit = {}) =
    Row(modifier.fillMaxWidth().heightIn(min = 36.dp).padding(horizontal = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Symbol(symbol, 13, tint = RequestColors.secondaryFg)
        Text(text, Modifier.weight(1f, fill = false), style = Type.dynamic(14), color = RequestColors.secondaryFg)
        trailing()
    }

@Composable
private fun AnsweredReport(entry: TimelineEntry, card: FeedbackCard, text: String) {
    var open by rememberSaveable(entry.itemId) { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp)) {
        AnsweredLine(if (card.declined) Sym.Remove else Sym.Check, text, Modifier.foldLine(open) { open = !open }.heightIn(min = 44.dp)) { FoldMark(open, 11, tint = RequestColors.secondaryFg) }
        if (open) Column(Modifier.padding(horizontal = 4.dp), Arrangement.spacedBy(10.dp)) { Report(card.fields, card.trace.takeIf { card.sentConversation }) }
    }
}

@Composable
private fun PendingReport(entry: TimelineEntry, card: FeedbackCard, actions: TimelineActions) {
    val scope = rememberCoroutineScope()
    var include by rememberSaveable(entry.itemId) { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf<String?>(null) }
    val enabled = !busy && actions.canAct && card.requestId != null
    fun send(yes: Boolean) {
        val id = card.requestId ?: return
        if (busy) return
        busy = true
        failure = null
        scope.launch { failure = actions.answerRequest(RequestAction.Feedback(id, yes, include)); busy = false }
    }
    RequestCard(Modifier.testTag("fd.feedback.card"), spacing = 12) {
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(stringResource(R.string.send_report_title), style = Type.dynamic(16, FontWeight.Bold), color = RequestColors.fg)
            RequestNote(stringResource(R.string.send_report_detail), 12)
        }
        card.trace?.let { trace ->
            val label = stringResource(R.string.include_conversation)
            Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
                Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                    Text(label, style = Type.dynamic(14), color = RequestColors.fg)
                    RequestNote(trace.hint, 12)
                }
                FondationSwitch(include, { include = it }, Modifier.testTag("fd.feedback.conversation").semantics { contentDescription = label }, enabled = enabled)
            }
        }
        Report(card.fields, card.trace.takeIf { include })
        AnswerFailure(failure)
        RequestButton(stringResource(R.string.send), { send(true) }, tone = RequestTone.Primary, enabled = enabled, busy = busy)
        RequestButton(stringResource(R.string.dont_send), { send(false) }, tone = RequestTone.Text, enabled = enabled)
    }
}

@Composable
private fun Report(fields: List<FeedbackField>, trace: FeedbackTrace?) {
    fields.forEach { f ->
        Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(2.dp)) {
            RequestNote(f.label, 12)
            SelectionContainer { Text(f.value, style = Type.dynamic(14), color = RequestColors.fg) }
        }
    }
    if (trace == null) return
    var open by rememberSaveable { mutableStateOf(false) }
    Box(Modifier.heightIn(min = 44.dp).pressable({ open = !open }), Alignment.CenterStart) { RequestNote(trace.summary + " · " + stringResource(if (open) R.string.hide else R.string.show), 12) }
    if (open) trace.lines.forEach { line ->
        val mono = Type.dynamic(12, design = FontDesign.Monospaced)
        Column {
            Text(line.line, style = mono, color = RequestColors.secondaryFg)
            line.text?.let { SelectionContainer { Text(it, style = mono, color = RequestColors.fg) } }
        }
    }
}
