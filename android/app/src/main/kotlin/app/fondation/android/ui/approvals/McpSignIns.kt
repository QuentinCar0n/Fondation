package app.fondation.android.ui.approvals

import androidx.compose.runtime.mutableStateMapOf
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.LenientJson
import app.fondation.android.data.bool
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import app.fondation.android.ui.thread.UiText
import app.fondation.android.R
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** Where the sign-in of a tool server stands on the machine. */
data class McpState(val signedIn: Boolean = false, val turnedOff: Boolean = false, val ownedByFondation: Boolean = false)

/**
 * The sign-in of the tool servers. All of it happens on the machine, which keeps the tokens: this
 * phone sees the address of the page to open and "signed in", nothing else. The address the user
 * pastes is sent once and never kept.
 */
class McpSignIns(private val api: DaemonApi) {
    private val states = mutableStateMapOf<String, McpState>()

    fun state(server: String): McpState? = states[server]

    suspend fun check(server: String) {
        val answer = parseObject(post("/api/mcp-oauth/check", server).getOrNull()?.takeIf { it.ok }?.body)
        val config = servers().firstOrNull { it.string("name") == server }
        states[server] = McpState(
            answer?.string("sign_in") == "signed-in", answer?.string("unavailable") == "turned-off" || config?.bool("enabled") == false, config != null,
        )
    }

    sealed interface Start {
        data class Page(val url: String) : Start
        data class Failed(val why: UiText) : Start
    }

    suspend fun start(server: String): Start {
        val answer = post("/api/mcp-oauth/sign-in/start", server).getOrNull() ?: return Start.Failed(UiText.of(R.string.mcp_no_environment))
        if (answer.status != 200) return Start.Failed(detail(answer.body))
        val url = parseObject(answer.body)?.string("authorization_url")?.takeIf { it.startsWith("https://") || it.startsWith("http://") }
        return url?.let { Start.Page(it) } ?: Start.Failed(UiText.of(R.string.mcp_no_page, server))
    }

    /** Null once the machine holds the sign-in. */
    suspend fun finish(server: String, address: String): UiText? {
        val answer = post("/api/mcp-oauth/sign-in/complete", server, address).getOrNull() ?: return UiText.of(R.string.mcp_no_environment)
        if (answer.status != 200) return detail(answer.body, R.string.mcp_cannot_continue)
        states[server] = (states[server] ?: McpState()).copy(signedIn = true)
        return null
    }

    /** Null once the server is off. */
    suspend fun turnOff(server: String): UiText? {
        val config = servers().firstOrNull { it.string("name") == server } ?: return UiText.of(R.string.mcp_no_environment)
        val body = JsonObject(config + ("enabled" to JsonPrimitive(false)))
        val answer = api.post("/api/mcp-servers", body.toString()).getOrNull() ?: return UiText.of(R.string.mcp_no_environment)
        if (!answer.ok) return detail(answer.body)
        states[server] = (states[server] ?: McpState()).copy(turnedOff = true)
        return null
    }

    private suspend fun servers(): List<JsonObject> =
        api.get("/api/mcp-servers").getOrNull()?.takeIf { it.ok }?.let { a -> runCatching { LenientJson.parseToJsonElement(a.body) as? JsonArray }.getOrNull() }.orEmpty().mapNotNull { it as? JsonObject }

    private suspend fun post(path: String, server: String, callback: String? = null) =
        api.post(path, buildJsonObject { put("server", server); callback?.let { put("callback_url", it) } }.toString())

    private fun detail(body: String, otherwise: Int = R.string.mcp_went_wrong): UiText = parseObject(body)?.string("detail")?.ifBlank { null }?.let { UiText.Raw(it) } ?: UiText.of(otherwise)
}

/** Names kept one per line, as on the Mac. */
internal fun namesOf(stored: String): List<String> = stored.split('\n').filter { it.isNotEmpty() }
internal fun withName(stored: String, name: String): String = if (name in namesOf(stored)) stored else if (stored.isEmpty()) name else "$stored\n$name"
