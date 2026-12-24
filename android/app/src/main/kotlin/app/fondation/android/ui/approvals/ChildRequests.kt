package app.fondation.android.ui.approvals

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.fondation.android.data.DaemonApi
import java.util.UUID
import kotlinx.coroutines.delay
import uniffi.fondation_client_core.ApprovalScope
import uniffi.fondation_client_core.ApprovalVerb
import uniffi.fondation_client_core.ChildRequest
import uniffi.fondation_client_core.ApprovalDecisionValue
import uniffi.fondation_client_core.answerQuestionCommand
import uniffi.fondation_client_core.approvalAnswer
import uniffi.fondation_client_core.childAnswer
import uniffi.fondation_client_core.childApprovalBody
import uniffi.fondation_client_core.childApprovalFailure
import uniffi.fondation_client_core.childRequests
import uniffi.fondation_client_core.questionAnswerFailure

/** What the sub-agents of a thread wait for, read again every 3 s while their chat is open. */
class ChildRequests(private val threadId: String, private val api: DaemonApi) {
    var list by mutableStateOf(emptyList<ChildRequest>())
        private set
    private val answers = mutableStateMapOf<String, AnswerStatus>()

    fun status(request: ChildRequest) = answers[request.id] ?: AnswerStatus()

    suspend fun follow() { while (true) { load(); delay(3_000) } }

    /** An answer that cannot be read keeps the list as it was. An older machine only lists the approvals. */
    suspend fun load() {
        for (route in listOf("child-requests", "child-approvals")) {
            val answer = api.get("/api/threads/$threadId/$route").getOrNull()?.takeIf { it.status == 200 } ?: continue
            list = childRequests(answer.body) ?: continue
            return
        }
    }

    suspend fun approve(request: ChildRequest, verb: ApprovalVerb) {
        val id = request.requestId ?: return
        val scope = when (approvalAnswer(verb, null)) {
            ApprovalDecisionValue.ApproveOnce -> ApprovalScope.ONCE
            ApprovalDecisionValue.ApproveSession -> ApprovalScope.SESSION
            is ApprovalDecisionValue.Deny -> ApprovalScope.DECLINE
            // Never made from a verb, never sent.
            ApprovalDecisionValue.Unknown -> return
        }
        send(request) {
            val a = api.post("/api/threads/${request.threadId}/child-approvals/$id", childApprovalBody(scope)).getOrNull()
            childApprovalFailure((a?.status ?: 0).toUShort(), a?.body.orEmpty())
        }
    }

    /** True once the machine took it: the field is then emptied. */
    suspend fun answer(request: ChildRequest, text: String): Boolean {
        val id = request.requestId ?: return false
        val said = childAnswer(text) ?: return false
        return send(request) {
            val command = answerQuestionCommand(request.threadId, id, said, emptyList())
            val a = api.post("/api/dispatch", """{"idempotency_key":"k_${UUID.randomUUID()}","command":$command}""").getOrNull()
            questionAnswerFailure((a?.status ?: 0).toUShort(), a?.body.orEmpty())
        }
    }

    private suspend fun send(request: ChildRequest, call: suspend () -> String?): Boolean {
        if (status(request).sending) return false
        answers[request.id] = AnswerStatus(sending = true)
        val failure = call()
        answers[request.id] = AnswerStatus(failure = failure)
        if (failure == null) load()
        return failure == null
    }
}
