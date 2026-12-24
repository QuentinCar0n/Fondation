package app.fondation.android.data

import java.util.Collections
import java.util.WeakHashMap
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import uniffi.fondation_client_core.BytesOptions
import uniffi.fondation_client_core.BytesResponse
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.HttpHeader
import uniffi.fondation_client_core.QueryItem
import uniffi.fondation_client_core.RequestBody
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.ThreadPageView
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.TimelineFeed
import uniffi.fondation_client_core.TimelineItemView
import uniffi.fondation_client_core.TimelineKind
import uniffi.fondation_client_core.TimelineLoad
import uniffi.fondation_client_core.TimelineModel
import uniffi.fondation_client_core.Transfer

/** An item as the machine sends it. */
class FakeItem(val id: String, val ordinal: Long, val run: String, val atMs: Long, val type: String, val fields: JsonObjectBuilder.() -> Unit) {
    fun json(threadId: String): String = buildJsonObject {
        put("id", id); put("thread_id", threadId); put("run_id", run); put("ordinal", ordinal); put("created_at_ms", atMs); put("updated_at_ms", atMs)
        put("kind", buildJsonObject { put("type", type); fields() })
    }.toString()
}

/** A thread of the fake machine: a page, then what happens to it, given to the models that follow it. */
class FakeThread(@Volatile var view: ThreadView, items: List<FakeItem>, private val earlier: List<FakeItem> = emptyList(), @Volatile var cached: Boolean = false) {
    private val items = CopyOnWriteArrayList(items)
    private val events = CopyOnWriteArrayList<(TimelineModel) -> Unit>()
    private val seen: MutableMap<TimelineModel, Int> = Collections.synchronizedMap(WeakHashMap())
    @Volatile private var hasEarlier = earlier.isNotEmpty()

    private fun threadJson() = buildJsonObject {
        put("id", view.id); put("project_id", view.projectId); put("title", view.title); put("provider_instance_id", view.providerInstanceId)
        put("model_id", view.modelId); put("worktree_path", view.worktreePath); put("branch", view.branch); put("pending_approvals", view.pendingApprovals.toLong())
        put("pending_request_kind", view.pendingRequestKind)
        put("run_state", buildJsonObject { put("kind", view.status); put("run_id", view.runId); put("started_at_ms", view.runStartedAtMs); put("code", view.runErrorCode); put("message", view.runErrorMessage) })
    }

    private fun page(items: List<FakeItem>, more: Boolean): String {
        val rows = items.joinToString(",") { it.json(view.id) }
        return """{"thread":${threadJson()},"items":[$rows],"has_earlier":$more,"total_items":${this.items.size + earlier.size}}"""
    }

    fun feed(model: TimelineModel): TimelineFeed {
        val known = events.size
        val done = seen[model] ?: run { model.load(page(items, hasEarlier), TimelineLoad.Recent, cached); known }
        for (i in done until known) events[i](model)
        seen[model] = maxOf(done, known)
        return TimelineFeed(open = true, cached = cached)
    }

    fun pageView() = ThreadPageView(view, hasEarlier, (items.size + earlier.size).toULong(), emptyList(), cached, emptyList(), emptyList())

    // What the machine does while the app looks.
    fun put(item: FakeItem) { items.removeIf { it.id == item.id }; items += item; events += { it.upsert(item.json(view.id)) } }
    /** Text added to a reply being written. [offset] counts bytes. */
    fun append(itemId: String, offset: Long, text: String) { events += { it.appendText(itemId, offset.toULong(), text, System.currentTimeMillis()) } }
    fun set(next: ThreadView) { view = next; events += { it.setThread(threadJson().toString()) } }
    fun confirm() { cached = false; val json = page(items, hasEarlier); events += { it.load(json, TimelineLoad.Recent, false) } }
    fun loadEarlier(): Boolean {
        if (!hasEarlier) return false
        hasEarlier = false
        val json = page(earlier, more = false)
        val before = items.minOf { it.ordinal }.toULong()
        events += { it.load(json, TimelineLoad.Earlier(before), false) }
        return true
    }
}

/** The calls behind a thread on screen. A thread without a [FakeThread] is made from the simple views of the fake client. */
class FakeThreadCalls : ThreadCalls {
    lateinit var owner: FakeCoreClient
    private fun views(threadId: String): List<TimelineItemView> = owner.timelines[threadId].orEmpty()
    val threads = ConcurrentHashMap<String, FakeThread>()
    /** Files the fake machine has, by the end of their path. */
    val files = ConcurrentHashMap<String, Pair<String, ByteArray>>()
    /** Width and height of the pictures among them. */
    val sizes = ConcurrentHashMap<String, Pair<Int, Int>>()
    @Volatile var earlierFailure: Throwable? = null
    val earlierLoads = CopyOnWriteArrayList<String>()
    @Volatile var gate: kotlinx.coroutines.CompletableDeferred<Unit>? = null
    private val simple = ConcurrentHashMap<TimelineModel, Int>()

    private fun view(id: String) = owner.shellValue?.activeThreads?.firstOrNull { it.id == id }

    override fun feedTimeline(threadId: String, model: TimelineModel): TimelineFeed {
        threads[threadId]?.let { return it.feed(model) }
        val items = views(threadId)
        if (items.isEmpty() && view(threadId) == null) return TimelineFeed(open = false, cached = false)
        val state = items.hashCode() * 31 + view(threadId).hashCode()
        if (simple.put(model, state) != state) {
            FakeThread(view(threadId) ?: ThreadView(threadId, "p1", "", "idle", 0L), items.map(::fakeItem), cached = items.any { it.cached }).feed(model)
        }
        return TimelineFeed(open = true, cached = items.any { it.cached })
    }

    override fun threadPage(threadId: String): ThreadPageView? = threads[threadId]?.pageView()
        ?: view(threadId)?.let { ThreadPageView(it, false, views(threadId).size.toULong(), emptyList(), false, emptyList(), emptyList()) }

    override suspend fun loadEarlier(threadId: String): Boolean { gate?.await(); earlierFailure?.let { throw it }; return (threads[threadId]?.loadEarlier() == true).also { earlierLoads += threadId } }
    override suspend fun loadGap(threadId: String, itemId: String) = Unit
    override suspend fun loadAround(threadId: String, ordinal: ULong) = Unit
    override suspend fun requestBytes(method: RequestMethod, path: String, query: List<QueryItem>, body: RequestBody?, options: BytesOptions, transfer: Transfer?): BytesResponse {
        val wanted = query.firstOrNull { it.name == "path" }?.value ?: path
        val name = files.keys.firstOrNull { wanted.endsWith(it) } ?: throw ClientException.Server(404u, "not found")
        val (type, bytes) = files.getValue(name)
        fun answer(type: String, bytes: ByteArray) = BytesResponse(200u, listOf(HttpHeader("content-type", type)), bytes.size.toULong(), bytes, null)
        if (!path.endsWith("/meta")) return answer(type, bytes)
        val (width, height) = sizes[name] ?: (0 to 0)
        return answer("application/json", """{"name":"$name","width":$width,"height":$height,"bytes":${bytes.size},"version":"1"}""".encodeToByteArray())
    }
}

/** The item behind a view of the first version of the app. */
private fun fakeItem(v: TimelineItemView): FakeItem {
    fun item(type: String, fields: JsonObjectBuilder.() -> Unit) = FakeItem(v.id, v.ordinal.toLong(), "r${v.ordinal}", 0L, type, fields)
    return when (val k = v.kind) {
        TimelineKind.User -> item("user_message") { put("text", v.text) }
        TimelineKind.Assistant -> item("assistant_message") { put("text", v.text); put("streaming", v.streaming) }
        is TimelineKind.Approval -> item("approval_request") { put("request_id", k.requestId); put("title", v.text); put("command", v.text.substringAfter(": ")); if (!k.pending) put("decision", "allow") }
        is TimelineKind.Question -> item("user_input_request") { put("request_id", k.requestId); put("prompt", v.text); if (!k.pending) put("answer", "ok") }
        else -> item("command_execution") { put("command", v.text); put("exit_code", 0) }
    }
}

internal fun jsonList(vararg values: JsonElement) = buildJsonArray { values.forEach { add(it) } }
internal fun jsonText(value: String): JsonElement = JsonPrimitive(value)
