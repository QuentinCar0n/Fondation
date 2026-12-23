package app.fondation.android.ui.message.web

import app.fondation.android.data.LenientJson
import app.fondation.android.data.string
import java.net.URI
import java.util.Base64
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject

/** What the page of a tool asks the user, or tells the app. */
sealed interface McpAsk {
    /** Two buttons: "Don't allow" and "Allow". */
    data class Tool(val name: String, val arguments: String) : McpAsk
    data class Message(val text: String) : McpAsk
    data class Link(val url: String) : McpAsk
    data class Files(val files: List<McpFile>) : McpAsk
}

class McpFile(val name: String, val data: ByteArray?)

interface McpHost {
    fun ask(ask: McpAsk, answer: (Boolean) -> Unit)
    fun send(text: String)
    fun openLink(url: String)
    fun saveFiles(files: List<McpFile>)
    fun display(fullScreen: Boolean)
    fun teardown()
    fun height(dp: Float)
}

/**
 * The host side of an MCP app: JSON-RPC from the page, answers marked `__fromHost`. A page never
 * acts by itself: a tool, a message, a link or a file waits for the user.
 */
class McpBridge(private val host: McpHost, private val reply: (String) -> Unit) {
    var fullScreen = false
    private val pretty = kotlinx.serialization.json.Json { prettyPrint = true }

    fun receive(text: String) {
        val message = runCatching { LenientJson.parseToJsonElement(text) as? JsonObject }.getOrNull() ?: return
        val method = message.string("method") ?: return
        val id = message["id"]
        val params = message["params"] as? JsonObject ?: JsonObject(emptyMap())
        when (method) {
            "ui/initialize" -> result(id) {
                put("protocolVersion", params.string("protocolVersion") ?: "2026-01-26")
                putJsonObject("hostInfo") { put("name", "fondation"); put("version", "1") }
                putJsonObject("hostCapabilities") { putJsonObject("serverTools") {}; putJsonObject("message") { putJsonObject("text") {} }; putJsonObject("openLinks") {}; putJsonObject("downloadFile") {} }
                putJsonObject("hostContext") { put("displayMode", mode()); putJsonArray("availableDisplayModes") { add(JsonPrimitive("inline")); add(JsonPrimitive("fullscreen")) } }
            }
            "ping" -> result(id) {}
            "tools/call" -> host.ask(McpAsk.Tool(params.string("name").orEmpty(), pretty.encodeToString(JsonElement.serializer(), params["arguments"] ?: JsonObject(emptyMap())))) { ok ->
                error(id, if (ok) "The agent runs this tool. Ask it in the conversation." else DECLINED)
            }
            "ui/message" -> {
                val content = params["content"]
                val parts = (content as? JsonArray)?.mapNotNull { it as? JsonObject } ?: listOfNotNull(content as? JsonObject)
                val text = parts.mapNotNull { it.string("text") }.joinToString("\n")
                host.ask(McpAsk.Message(text)) { ok -> if (ok) { host.send(text); result(id) {} } else error(id, DECLINED) }
            }
            "ui/open-link" -> {
                val url = params.string("url")
                val web = url?.let { runCatching { URI(it).scheme?.lowercase() }.getOrNull() } in setOf("http", "https")
                if (url == null || !web) return error(id, "Only http(s) links can be opened.", -32602)
                host.ask(McpAsk.Link(url)) { ok -> if (ok) { host.openLink(url); result(id) {} } else error(id, DECLINED) }
            }
            "ui/download-file" -> {
                val files = files(params["contents"]) ?: return error(id, "ui/download-file needs embedded resources or resource links.", -32602)
                host.ask(McpAsk.Files(files)) { ok -> if (ok) save(id, files) else result(id) { put("isError", true) } }
            }
            "ui/request-display-mode" -> {
                val wanted = params.string("mode")
                if (wanted == "inline" || wanted == "fullscreen") { fullScreen = wanted == "fullscreen"; host.display(fullScreen) }
                result(id) { put("mode", mode()) }
            }
            "ui/notifications/request-teardown" -> host.teardown()
            "ui/notifications/size-changed" -> (params["height"] as? JsonPrimitive)?.doubleOrNull?.let { host.height(it.toFloat()) }
            else -> if (id != null) error(id, "Method not found: $method", -32601)
        }
    }

    private fun mode() = if (fullScreen) "fullscreen" else "inline"

    private fun save(id: JsonElement?, files: List<McpFile>) {
        for (f in files) {
            val data = f.data ?: return error(id, "${f.name} has no contents.")
            if (data.size > MAX_BYTES) return error(id, "${f.name} is too large to save.")
        }
        host.saveFiles(files)
        result(id) {}
    }

    private fun result(id: JsonElement?, fields: kotlinx.serialization.json.JsonObjectBuilder.() -> Unit) = send(id) { putJsonObject("result", fields) }
    private fun error(id: JsonElement?, text: String, code: Int = -32000) = send(id) { putJsonObject("error") { put("code", code); put("message", text) } }
    private fun send(id: JsonElement?, body: kotlinx.serialization.json.JsonObjectBuilder.() -> Unit) =
        reply(buildJsonObject { put("jsonrpc", "2.0"); put("id", id ?: JsonNull); body(); put("__fromHost", true) }.toString())

    companion object {
        const val DECLINED = "Declined by the user."
        const val MAX_BYTES = 25 * 1024 * 1024

        /** Null: nothing to save, or something else than a file. */
        internal fun files(contents: JsonElement?): List<McpFile>? {
            val list = (contents as? JsonArray)?.map { it as? JsonObject ?: return null }?.takeIf { it.isNotEmpty() } ?: return null
            return list.map { entry ->
                when (entry.string("type")) {
                    "resource" -> {
                        val r = entry["resource"] as? JsonObject ?: return null
                        val data = r.string("blob")?.let { runCatching { Base64.getDecoder().decode(it) }.getOrNull() } ?: r.string("text")?.encodeToByteArray()
                        McpFile(name(r.string("uri"), r.string("name")), data)
                    }
                    "resource_link" -> McpFile(name(entry.string("uri") ?: return null, entry.string("name")), null)
                    else -> return null
                }
            }
        }

        /** The last part of the name, so that a page cannot choose a folder. */
        private fun name(uri: String?, name: String?): String {
            val last = (name?.takeIf { it.isNotEmpty() } ?: uri?.substringBefore('?')?.trimEnd('/').orEmpty()).substringAfterLast('/').substringAfterLast('\\')
            return last.ifEmpty { "download" }
        }

        /** Sends to the app what the page posts to its host. The script of the iPhone app, with the name of the channel here. */
        private const val SHIM = """(function(){
  const send = (m) => window.mcpHost.postMessage(JSON.stringify(m));
  const orig = window.postMessage.bind(window);
  const hook = function(m, o){ if (m && m.jsonrpc === '2.0' && (m.method || false) && !m.__fromHost) { send(m); return; } return orig(m, o || '*'); };
  try { window.parent.postMessage = hook; } catch(e) {}
  window.postMessage = hook;
  window.__mcpHostReply = function(m){ window.dispatchEvent(new MessageEvent('message', { data: m, source: window.parent })); };
})();"""

        /** The page with the script before any of its own, and its doctype still first. */
        internal fun withShim(html: String): String {
            val script = "<script>$SHIM</script>"
            val after = Regex("(?is)<head[^>]*>").find(html) ?: Regex("(?is)<html[^>]*>").find(html) ?: Regex("(?is)^\\s*<!doctype[^>]*>").find(html)
            val at = after?.range?.last?.plus(1) ?: 0
            return html.substring(0, at) + script + html.substring(at)
        }
    }
}
