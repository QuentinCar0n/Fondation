package app.fondation.android.ui.approvals

import androidx.compose.runtime.mutableStateMapOf
import app.fondation.android.data.DaemonAnswer
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.MediaLoader
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import app.fondation.android.ui.attachments.AssetUploads
import app.fondation.android.ui.attachments.CoreAssetUploads
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import uniffi.fondation_client_core.ApprovalDecisionValue
import uniffi.fondation_client_core.ApprovalVerb
import uniffi.fondation_client_core.BytesOptions
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.TurnAttachment
import uniffi.fondation_client_core.UserInputDraft
import uniffi.fondation_client_core.UserInputQuestion
import uniffi.fondation_client_core.actionFailureText
import uniffi.fondation_client_core.answerQuestionCommand
import uniffi.fondation_client_core.answerQuestionsCommand
import uniffi.fondation_client_core.answerTimeout
import uniffi.fondation_client_core.approvalAnswer
import uniffi.fondation_client_core.dismissQuestionsCommand
import uniffi.fondation_client_core.questionAnswerFailure
import uniffi.fondation_client_core.respondApprovalCommand

/** Where the answer of a card stands. */
data class AnswerStatus(val sending: Boolean = false, val failure: String? = null)

/**
 * The answers given to the cards of a thread. A card is answered once: its buttons stay off until
 * the machine closes it, until it refuses, or until [answerTimeout] passes without news. Held by
 * the thread, not by the row, so that a card scrolled away and back does not offer its buttons again.
 */
class ThreadRequests(
    private val threadId: String, private val api: DaemonApi, private val repo: FondationRepository, private val scope: CoroutineScope,
    uploads: AssetUploads = CoreAssetUploads(repo), private val project: () -> String? = { null }, val media: MediaLoader? = null, private val afterwards: suspend () -> Unit = {},
) {
    val files = QuestionFiles(uploads, scope)
    val mcp = McpSignIns(api)
    val projectId: String? get() = project()
    private val answers = mutableStateMapOf<String, AnswerStatus>()

    fun status(requestId: String?): AnswerStatus = requestId?.let { answers[it] } ?: AnswerStatus()

    /** Only the words of the core leave here: a verb this app does not know cannot be made. */
    fun approve(requestId: String, verb: ApprovalVerb, note: String? = null, onTaken: () -> Unit = {}) {
        val decision = approvalAnswer(verb, note)
        val title = if (decision is ApprovalDecisionValue.Deny) "Couldn't decline the request" else "Couldn't approve the request"
        send(requestId, respondApprovalCommand(threadId, requestId, decision), refusal(title), onTaken)
    }

    /** The answer of a single question; an empty one dismisses it. [onRefused] gives the files back to the draft. */
    fun answer(requestId: String, text: String, files: List<TurnAttachment> = emptyList(), onRefused: () -> Unit = {}): Boolean {
        val title = if (text.isEmpty()) "Couldn't dismiss the question" else "Couldn't send your answer"
        val command = answerQuestionCommand(threadId, requestId, text, if (text.isEmpty()) emptyList() else files)
        return send(requestId, command, { a -> refusal(title)(a)?.also { onRefused() } })
    }

    fun answerForm(requestId: String, questions: List<UserInputQuestion>, drafts: Map<String, UserInputDraft>) {
        val command = answerQuestionsCommand(threadId, requestId, questions, drafts) ?: return
        send(requestId, command, ::formFailure)
    }

    fun dismissForm(requestId: String) { send(requestId, dismissQuestionsCommand(threadId, requestId), ::formFailure) }

    /** The stop button of a form: the run ends, the question with it. */
    fun stopRun(requestId: String) {
        scope.launch {
            val command = buildJsonObject { put("type", "cancel_run"); put("thread_id", threadId); put("reason", "user_stop") }.toString()
            refusal("Couldn't stop")(dispatch(command))?.let { answers[requestId] = AnswerStatus(failure = it) }
            afterwards()
        }
    }

    /** Writes a file in the project of the thread. Null when it is there, else why it is not. */
    suspend fun saveFile(path: String, content: String): String? {
        val id = projectId ?: return "This thread has no project."
        val answer = api.put("/api/projects/$id/file", buildJsonObject { put("path", path); put("content", content) }.toString()).getOrNull()
        return when {
            answer?.ok == true -> null
            answer == null -> actionFailureText(0u, "")
            else -> (parseObject(answer.body)?.let { it.string("error") ?: it.string("detail") } ?: answer.body.takeUnless { it.trimStart().startsWith("{") })?.ifBlank { null } ?: "HTTP ${answer.status}"
        }
    }

    /** Starts the move of the thread to another machine. Null once it is under way. */
    suspend fun startMove(environmentId: String, addProject: Boolean, otherwise: String): String? {
        val answer = api.post("/api/threads/$threadId/handoff", buildJsonObject { put("environment_id", environmentId); put("add_project", addProject) }.toString()).getOrNull()
        return if (answer?.ok == true) null else answer?.body?.takeUnless { it.isBlank() || it.trimStart().startsWith("{") } ?: otherwise
    }

    /** A picture of the machine: the status, 0 without an answer, and its bytes. */
    suspend fun bytes(path: String): Pair<Int, ByteArray?> {
        val answer = repo.call { requestBytes(RequestMethod.GET, path, emptyList(), null, BytesOptions(idleTimeoutMs = 15_000u, anyStatus = true, maxInMemory = 16uL * 1024uL * 1024uL), null) }.getOrNull()
        return (answer?.status?.toInt() ?: 0) to answer?.data
    }

    private fun formFailure(a: DaemonAnswer?) = questionAnswerFailure((a?.status ?: 0).toUShort(), a?.body.orEmpty())

    private fun refusal(title: String): (DaemonAnswer?) -> String? = { a ->
        if (a?.ok == true) null else "$title. ${actionFailureText((a?.status ?: 0).toUShort(), a?.body.orEmpty())}"
    }

    private fun send(requestId: String, command: String, failure: (DaemonAnswer?) -> String?, onTaken: () -> Unit = {}): Boolean {
        if (status(requestId).sending) return false
        val mine = AnswerStatus(sending = true)
        answers[requestId] = mine
        scope.launch {
            val refused = failure(dispatch(command))
            if (refused != null) answers[requestId] = AnswerStatus(failure = refused) else { onTaken(); afterwards() }
        }
        val wait = answerTimeout()
        scope.launch {
            delay(wait.afterMs.toLong())
            // The same object: this answer still waits, not a later one.
            if (answers[requestId] === mine) answers[requestId] = AnswerStatus(failure = wait.text)
        }
        return true
    }

    private suspend fun dispatch(command: String): DaemonAnswer? =
        api.post("/api/dispatch", """{"idempotency_key":"k_${UUID.randomUUID()}","command":$command}""").getOrNull()
}
