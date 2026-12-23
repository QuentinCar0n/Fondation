package app.fondation.android.ui.approvals

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.bool
import app.fondation.android.data.objects
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.TimelineActions
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonObject
import uniffi.fondation_client_core.HandoffMove
import uniffi.fondation_client_core.RequestAction
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineHandoffRequest
import uniffi.fondation_client_core.handoffMove

private data class Candidate(val id: String, val label: String, val linked: Boolean, val hasProject: Boolean, val canClone: Boolean, val reason: String?)

private class HandoffItem(val json: String) {
    val candidates = parseObject(json)?.let { it["kind"] as? JsonObject }?.objects("candidates").orEmpty().map {
        Candidate(it.string("environment_id").orEmpty(), it.string("label").orEmpty(), it.bool("linked") != false, it.bool("has_project") != false, it.bool("can_clone") == true, it.string("reason"))
    }
}

/** The agent asks to go on with the thread on another machine. */
@Composable
fun HandoffRequestCard(entry: TimelineEntry, request: TimelineHandoffRequest, actions: TimelineActions) {
    val answer = request.answer
    if (!request.pending) { AnsweredLine(if (answer == "Not moved") Sym.Remove else Sym.TrendFlat, answer.orEmpty()); return }
    val scope = rememberCoroutineScope()
    val item by produceState<HandoffItem?>(null, entry) { value = withContext(Dispatchers.Default) { actions.itemJson(entry.itemId)?.let(::HandoffItem) } }
    var picked by rememberSaveable(entry.itemId) { mutableStateOf(request.selected) }
    var busy by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf<String?>(null) }
    val move: HandoffMove? = remember(item, picked) { item?.let { i -> runCatching { handoffMove(i.json, picked) }.getOrNull() } }
    val known = item?.candidates.orEmpty().associateBy { it.id }
    val target = known[move?.environmentId]
    val enabled = !busy && actions.canAct && request.requestId != null
    val generic = stringResource(R.string.thread_not_moved)
    fun answer(moves: HandoffMove?) {
        val id = request.requestId ?: return
        if (busy) return
        busy = true
        failure = null
        scope.launch {
            // The answer alone moves nothing: the machine starts the move on its own route.
            val refused = moves?.let { actions.requests.startMove(it.environmentId.orEmpty(), it.action == "clone_move", generic) }
            failure = refused ?: actions.answerRequest(RequestAction.Handoff(id, moves?.action ?: "decline", moves?.environmentId))
            busy = false
        }
    }
    RequestCard(Modifier.testTag("fd.handoff.card"), spacing = 12) {
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(stringResource(R.string.move_thread_title), style = Type.dynamic(16, FontWeight.Bold), color = RequestColors.fg)
            RequestNote(stringResource(if (request.options.isEmpty()) R.string.no_linked_machines else R.string.move_thread_detail), 12)
        }
        request.reason?.takeIf { it.isNotBlank() }?.let { RequestNote(it) }
        AnswerFailure(failure)
        if (request.options.isNotEmpty()) {
            val notLinked = stringResource(R.string.not_linked_yet)
            val rows = request.options.map { o ->
                val c = known[o.environmentId]
                RequestChoice(o.environmentId, c?.label ?: o.title, if (c?.linked == false) notLinked else c?.reason, o.selectable)
            }.sortedBy { known[it.id]?.linked == false }
            RequestChoices(stringResource(R.string.machine), rows, move?.environmentId, enabled = enabled) { picked = it }
        }
        if (target?.linked == false) RequestNote(stringResource(R.string.link_before_move, target.label), 12)
        if (target != null && target.canClone && !target.hasProject) RequestNote(stringResource(R.string.no_project_there), 12)
        RequestButton(move?.title ?: stringResource(R.string.move), { answer(move) }, tone = RequestTone.Primary, enabled = enabled && move?.environmentId != null, busy = busy)
        RequestButton(stringResource(R.string.not_now), { answer(null) }, tone = RequestTone.Text, enabled = enabled)
    }
}
