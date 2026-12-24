package app.fondation.android.ui.chats

import app.fondation.android.data.DaemonAnswer
import app.fondation.android.data.DaemonApi
import java.util.UUID
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import uniffi.fondation_client_core.ThreadBulkResult
import uniffi.fondation_client_core.snoozeThreadCommand
import uniffi.fondation_client_core.threadBulkResult
import uniffi.fondation_client_core.threadCommandRefusal

/** The writes of the list. Each one answers why a thread was refused, by thread id; empty when all were taken. */
class ChatActions(private val api: DaemonApi) {
    private suspend fun post(path: String, json: String): DaemonAnswer = api.post(path, json).getOrElse { DaemonAnswer(0, "") }

    /** A command goes in an envelope with a key: the machine runs a key once. */
    private suspend fun dispatch(command: String): String? {
        val a = post("/api/dispatch", "{\"idempotency_key\":\"${UUID.randomUUID()}\",\"command\":$command}")
        return threadCommandRefusal(a.status.toUShort(), a.body)
    }

    private suspend fun each(ids: List<String>, command: (String) -> String): Map<String, String> = buildMap {
        ids.forEach { id -> dispatch(command(id))?.let { put(id, it) } }
    }

    suspend fun settle(ids: List<String>, settled: Boolean) = each(ids) {
        buildJsonObject { put("type", "settle_thread"); put("thread_id", it); put("settled", settled) }.toString()
    }

    /** [until] by thread: null wakes it. */
    suspend fun snooze(until: Map<String, Long?>) = each(until.keys.toList()) { snoozeThreadCommand(it, until[it]) }

    suspend fun pin(ids: List<String>, pinned: Boolean) = update(ids) { put("pinned", JsonPrimitive(pinned)) }
    suspend fun rename(id: String, title: String) = update(listOf(id)) { put("title", JsonPrimitive(title)) }
    /** An empty name takes the threads out of their group. */
    suspend fun group(ids: List<String>, name: String) = update(ids) { put("group_name", JsonPrimitive(name)) }

    private suspend fun update(ids: List<String>, change: kotlinx.serialization.json.JsonObjectBuilder.() -> Unit) = each(ids) {
        buildJsonObject { put("type", "update_thread"); put("thread_id", it); change() }.toString()
    }

    suspend fun delete(ids: List<String>) = each(ids) { buildJsonObject { put("type", "delete_thread"); put("thread_id", it) }.toString() }

    suspend fun autoSettle(id: String, never: Boolean) = each(listOf(id)) {
        buildJsonObject { put("type", "set_thread_auto_settle"); put("thread_id", it); put("disabled", never) }.toString()
    }

    /** The whole order of the pinned chats. Null when the machine took it. */
    suspend fun reorderPinned(ids: List<String>): String? = dispatch(
        buildJsonObject {
            put("type", "reorder_threads"); put("section", "pinned")
            putJsonArray("thread_ids") { ids.forEach { add(JsonPrimitive(it)) } }
        }.toString(),
    )

    suspend fun archive(ids: List<String>, archived: Boolean): ThreadBulkResult = bulk("/api/threads/archive", ids) { put("archived", archived) }
    suspend fun regenerateTitles(ids: List<String>): ThreadBulkResult = bulk("/api/threads/regenerate-titles", ids) { }

    private suspend fun bulk(path: String, ids: List<String>, more: kotlinx.serialization.json.JsonObjectBuilder.() -> Unit): ThreadBulkResult {
        val a = post(path, buildJsonObject { putJsonArray("thread_ids") { ids.forEach { add(JsonPrimitive(it)) } }; more() }.toString())
        return threadBulkResult(a.status.toUShort(), a.body, ids)
    }

    /** Null when the folder of the thread became a project. */
    suspend fun turnIntoProject(id: String): String? {
        val a = post("/api/shell/threads/$id/turn-into-project", "{}")
        return when {
            a.ok -> null
            a.status == 0 -> "The environment did not answer."
            else -> a.body.trim().ifEmpty { "An error occurred." }
        }
    }

    suspend fun excludeFromBackup(id: String, excluded: Boolean): Boolean =
        post("/api/memory/threads/$id/exclude", buildJsonObject { put("excluded", excluded) }.toString()).ok
}
