package app.fondation.android.ui.chats

import app.fondation.android.data.DaemonApi
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import uniffi.fondation_client_core.HostPressureSample
import uniffi.fondation_client_core.ProjectRepository
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.hostPressure
import uniffi.fondation_client_core.projectRepositories
import uniffi.fondation_client_core.threadList

/** An issue linked to a thread. */
data class IssueLink(val threadId: String, val url: String, val number: Long?) {
    /** `#7`, else the end of the address. */
    val key: String get() = number?.let { "#$it" } ?: url.trimEnd('/').substringAfterLast('/').ifEmpty { url }
}

/** What the list shows beside the threads of the shell. A read that fails keeps the last answer. */
data class ChatsExtras(
    val settled: List<ThreadView> = emptyList(),
    val archived: List<ThreadView> = emptyList(),
    val repositories: List<ProjectRepository> = emptyList(),
    val goals: Set<String> = emptySet(),
    val botThreads: Set<String> = emptySet(),
    /** First pull request linked to each thread. */
    val pullRequests: Map<String, Long> = emptyMap(),
    val issues: Map<String, List<IssueLink>> = emptyMap(),
    val backupExcluded: Set<String> = emptySet(),
    /** The machine is short of memory or processors. */
    val pressure: HostPressureSample? = null,
)

class ChatsData(private val api: DaemonApi) {
    private val _extras = MutableStateFlow(ChatsExtras())
    val extras: StateFlow<ChatsExtras> = _extras.asStateFlow()

    private suspend fun body(path: String, query: Map<String, String> = emptyMap()): String? =
        api.get(path, query).getOrNull()?.takeIf { it.ok }?.body

    suspend fun settled() { body("/api/shell/archived")?.let { b -> val l = threadList(b); _extras.update { it.copy(settled = l) } } }
    suspend fun archived() { body("/api/threads/archived")?.let { b -> val l = threadList(b); _extras.update { it.copy(archived = l) } } }
    suspend fun repositories() { body("/api/project-repositories")?.let { b -> val l = projectRepositories(b); _extras.update { it.copy(repositories = l) } } }

    suspend fun goals() {
        val ids = (parse(body("/api/threads/goals/active")) as? JsonObject)?.get("thread_ids") as? JsonArray ?: return
        _extras.update { it.copy(goals = ids.mapNotNull { id -> id.jsonPrimitive.contentOrNull }.toSet()) }
    }

    suspend fun bots() {
        val answer = parse(body("/api/bots"))
        val list = answer as? JsonArray ?: (answer as? JsonObject)?.get("bots") as? JsonArray ?: return
        val homes = list.mapNotNull { (it as? JsonObject)?.text("home_thread_id") }
        _extras.update { it.copy(botThreads = homes.toSet()) }
    }

    suspend fun links() = coroutineScope {
        val prs = async { parse(body("/api/thread-links", mapOf("kind" to "pr"))) as? JsonArray }
        val issues = async { parse(body("/api/thread-links", mapOf("kind" to "issue"))) as? JsonArray }
        prs.await()?.let { list ->
            val first = LinkedHashMap<String, Long>()
            list.forEach { l ->
                val o = l as? JsonObject ?: return@forEach
                val thread = o.text("thread_id") ?: return@forEach
                o["number"]?.jsonPrimitive?.longOrNull?.let { first.putIfAbsent(thread, it) }
            }
            _extras.update { it.copy(pullRequests = first) }
        }
        issues.await()?.let { list ->
            val all = list.mapNotNull { l ->
                val o = l as? JsonObject ?: return@mapNotNull null
                IssueLink(o.text("thread_id") ?: return@mapNotNull null, o.text("url") ?: return@mapNotNull null, o["number"]?.jsonPrimitive?.longOrNull)
            }
            _extras.update { it.copy(issues = all.distinct().groupBy(IssueLink::threadId)) }
        }
    }

    suspend fun backup() {
        val config = (parse(body("/api/memory")) as? JsonObject)?.get("config") as? JsonObject ?: return
        val ids = config["excludedThreads"] as? JsonArray ?: return
        _extras.update { it.copy(backupExcluded = ids.mapNotNull { id -> id.jsonPrimitive.contentOrNull }.toSet()) }
    }

    suspend fun pressure() { body("/api/host-pressure")?.let { b -> val p = runCatching { hostPressure(b) }.getOrNull(); _extras.update { it.copy(pressure = p?.takeIf { s -> s.kinds.isNotEmpty() }) } } }

    /** Threads with a message that holds [query]. Null: the search did not work. */
    suspend fun messageHits(query: String): Set<String>? {
        val answer = parse(body("/api/search", mapOf("q" to query)))
        val hits = answer as? JsonArray ?: (answer as? JsonObject)?.get("hits") as? JsonArray ?: return null
        return hits.mapNotNull { (it as? JsonObject)?.text("thread_id") }.toSet()
    }

    /** Another machine: nothing of the last one stays. */
    fun clear() { _extras.value = ChatsExtras() }

    private fun parse(body: String?): JsonElement? = body?.let { runCatching { Json.parseToJsonElement(it) }.getOrNull() }
}

private fun JsonObject.text(key: String): String? = runCatching { get(key)?.jsonPrimitive?.contentOrNull }.getOrNull()?.takeIf { it.isNotEmpty() }
