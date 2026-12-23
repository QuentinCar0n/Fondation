package app.fondation.android.data

import java.util.UUID
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import uniffi.fondation_client_core.EditFromHereResult
import uniffi.fondation_client_core.RevertOutcome
import uniffi.fondation_client_core.TimelineRetryOutcome
import uniffi.fondation_client_core.actionFailureText
import uniffi.fondation_client_core.editFromHereRequest
import uniffi.fondation_client_core.editFromHereResult
import uniffi.fondation_client_core.revertOutcome
import uniffi.fondation_client_core.snoozeThreadCommand
import uniffi.fondation_client_core.threadBulkResult
import uniffi.fondation_client_core.threadCommandRefusal
import uniffi.fondation_client_core.timelineRetryResult

internal val LenientJson = Json { ignoreUnknownKeys = true; isLenient = true }

internal fun parseObject(text: String?): JsonObject? =
    text?.let { runCatching { LenientJson.parseToJsonElement(it) as? JsonObject }.getOrNull() }

internal fun JsonObject.string(name: String): String? = (this[name] as? JsonPrimitive)?.takeIf { it !is JsonNull }?.contentOrNull
internal fun JsonObject.bool(name: String): Boolean? = (this[name] as? JsonPrimitive)?.booleanOrNull
internal fun JsonObject.long(name: String): Long? = (this[name] as? JsonPrimitive)?.longOrNull
internal fun JsonObject.objects(name: String): List<JsonObject> = (this[name] as? JsonArray).orEmpty().mapNotNull { it as? JsonObject }
internal fun JsonElement?.orEmpty(): List<JsonElement> = (this as? JsonArray) ?: emptyList()

/** What the machine made of "Force stop". */
data class ForceStop(val outcome: String, val sharedWith: Int)

/** Output of a command: the text, or why there is none (`timeline_command_output`). */
data class CommandOutput(val output: String? = null, val error: String? = null)

/**
 * The commands of a thread. Each one answers null when the machine took it, else the reason to
 * show: nothing fails in silence.
 */
class ThreadRemote(private val api: DaemonApi, private val repo: FondationRepository) {
    /** A command of `/api/dispatch`. */
    suspend fun dispatch(type: String, fields: JsonObjectBuilder.() -> Unit = {}): String? =
        send(buildJsonObject { put("type", type); fields() })

    private suspend fun send(command: JsonObject): String? {
        val body = buildJsonObject { put("idempotency_key", "k_${UUID.randomUUID()}"); put("command", command) }
        val answer = api.post("/api/dispatch", body.toString()).getOrNull()
        return threadCommandRefusal((answer?.status ?: 0).toUShort(), answer?.body.orEmpty()).also { if (it == null) refresh() }
    }

    private suspend fun refresh() { repo.call { refreshShell() } }

    suspend fun rename(threadId: String, title: String) = dispatch("update_thread") { put("thread_id", threadId); put("title", title) }
    suspend fun pin(threadId: String, pinned: Boolean) = dispatch("update_thread") { put("thread_id", threadId); put("pinned", pinned) }
    suspend fun delete(threadId: String) = dispatch("delete_thread") { put("thread_id", threadId) }
    suspend fun settle(threadId: String, settled: Boolean) = dispatch("settle_thread") { put("thread_id", threadId); put("settled", settled) }
    suspend fun wake(threadId: String): String? = parseObject(snoozeThreadCommand(threadId, null))?.let { send(it) }
    suspend fun coordinator(threadId: String, on: Boolean) =
        dispatch("set_thread_mode") { put("thread_id", threadId); put("mode", if (on) "coordinator" else "normal") }
    suspend fun promoteSubagent(threadId: String) = dispatch("promote_subagent") { put("thread_id", threadId) }
    suspend fun cancelRun(threadId: String) = dispatch("cancel_run") { put("thread_id", threadId); put("reason", "user_stop") }

    suspend fun archive(threadId: String, archived: Boolean): String? {
        val body = buildJsonObject { put("thread_ids", JsonArray(listOf(JsonPrimitive(threadId)))); put("archived", archived) }
        val answer = api.post("/api/threads/archive", body.toString()).getOrNull()
        val result = threadBulkResult((answer?.status ?: 0).toUShort(), answer?.body.orEmpty(), listOf(threadId))
        refresh()
        return result.failures[threadId] ?: result.failures.values.firstOrNull()
    }

    /** The id of the fork, or null when the machine did not confirm it. */
    suspend fun fork(threadId: String, upTo: ULong, title: String): String? {
        val id = "thr_${UUID.randomUUID().toString().take(8)}"
        val refusal = dispatch("fork_thread") {
            put("new_thread_id", id); put("source_thread_id", threadId); put("up_to_ordinal", upTo.toLong()); put("title", "$title fork")
        }
        return id.takeIf { refusal == null }
    }

    sealed interface Retry {
        data object Started : Retry
        /** An older machine: send the message again. */
        data object Unsupported : Retry
        data class Refused(val reason: String?) : Retry
    }

    suspend fun retryTurn(threadId: String): Retry {
        val answer = api.post("/api/threads/$threadId/retry-turn").getOrNull() ?: return Retry.Refused(actionFailureText(0u, ""))
        val result = timelineRetryResult(answer.status.toUShort())
        return when (result.outcome) {
            TimelineRetryOutcome.STARTED -> Retry.Started
            TimelineRetryOutcome.UNSUPPORTED -> Retry.Unsupported
            TimelineRetryOutcome.REFUSED -> Retry.Refused(if (result.showsRefusal) actionFailureText(answer.status.toUShort(), answer.body) else null)
        }
    }

    suspend fun resumeAfterRestart(threadId: String): String? = plain(api.post("/api/threads/$threadId/resume-after-restart"))

    /** Null when the files are back; an older machine takes a command instead. */
    suspend fun rollback(threadId: String, checkpointId: String): String? {
        val answer = api.post("/api/threads/$threadId/checkpoints/$checkpointId/revert").getOrNull()
        return when (val outcome = revertOutcome((answer?.status ?: 0).toUShort(), answer?.body.orEmpty())) {
            is RevertOutcome.Reverted -> null
            RevertOutcome.UseCommand -> dispatch("rollback_checkpoint") {
                put("thread_id", threadId); put("checkpoint_id", checkpointId); put("provider_can_rollback", true)
            }
            is RevertOutcome.Failed -> outcome.message
        }
    }

    suspend fun editFromHere(threadId: String, ordinal: ULong, revertFiles: Boolean): Pair<EditFromHereResult?, String?> {
        val request = editFromHereRequest(threadId, ordinal, revertFiles)
        val answer = api.post(request.path, request.bodyJson).getOrNull()
        val status = (answer?.status ?: 0).toUShort()
        val result = editFromHereResult(status, answer?.body.orEmpty())
        return result to if (result == null) actionFailureText(status, answer?.body.orEmpty()) else null
    }

    suspend fun commandOutput(commandId: String): CommandOutput {
        val answer = api.get("/api/command-output/$commandId").getOrElse { return CommandOutput(error = it.uiError.let { e -> (e as? UiError.Other)?.userText() ?: "The machine did not answer." }) }
        val body = parseObject(answer.body)
        if (!answer.ok) return CommandOutput(error = body?.string("error") ?: "HTTP ${answer.status}")
        val since = body?.long("kept_since_ms")
        if (body?.bool("available") == false && since != null) return CommandOutput(error = "fondation.output-gone:$since")
        return CommandOutput(output = body?.string("output").orEmpty())
    }

    /** Null: the machine did not answer. */
    suspend fun agentAlive(threadId: String): Boolean? =
        parseObject(api.get("/api/shell/agent-alive", mapOf("thread_id" to threadId)).getOrNull()?.takeIf { it.ok }?.body)?.bool("alive")

    suspend fun forceStop(threadId: String): ForceStop? {
        val answer = api.post("/api/shell/force-stop", buildJsonObject { put("thread_id", threadId) }.toString()).getOrNull()
            ?.takeIf { it.status == 200 || it.status == 204 } ?: return null
        refresh()
        val body = parseObject(answer.body)
        return ForceStop(body?.string("outcome") ?: "stopped", body?.get("shared_with_thread_ids").orEmpty().size)
    }

    /** The setup of the worktree as the machine tells it, null without one. */
    suspend fun worktreeSetup(threadId: String): String? = api.get("/api/threads/$threadId/worktree-setup").getOrNull()?.takeIf { it.status == 200 }?.body
    suspend fun workLocally(threadId: String): String? = plain(api.post("/api/threads/$threadId/work-locally"))

    private fun plain(answer: Result<DaemonAnswer>): String? {
        val a = answer.getOrNull()
        return if (a?.ok == true) null else actionFailureText((a?.status ?: 0).toUShort(), a?.body.orEmpty())
    }
}
