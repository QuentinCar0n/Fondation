package app.fondation.android.ui.message

import app.fondation.android.data.ReadAloud
import app.fondation.android.ui.message.web.McpAsk
import app.fondation.android.ui.message.web.McpBridge
import app.fondation.android.ui.message.web.McpFile
import app.fondation.android.ui.message.web.McpHost
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class McpBridgeTest {
    private val asked = ArrayList<McpAsk>()
    private val done = ArrayList<String>()
    private val replies = ArrayList<String>()
    private var agree = true
    private val bridge = McpBridge(object : McpHost {
        override fun ask(ask: McpAsk, answer: (Boolean) -> Unit) { asked += ask; answer(agree) }
        override fun send(text: String) { done += "send $text" }
        override fun openLink(url: String) { done += "open $url" }
        override fun saveFiles(files: List<McpFile>) { done += "save ${files.joinToString { it.name }}" }
        override fun display(fullScreen: Boolean) { done += "full $fullScreen" }
        override fun teardown() { done += "teardown" }
        override fun height(dp: Float) { done += "height $dp" }
    }) { replies += it }

    private fun call(method: String, params: String = "{}") { bridge.receive("""{"jsonrpc":"2.0","id":1,"method":"$method","params":$params}""") }

    @Test fun theHostPresentsItself() {
        call("ui/initialize", """{"protocolVersion":"2026-02-01"}""")
        assertTrue("\"protocolVersion\":\"2026-02-01\"" in replies.single() && "\"name\":\"fondation\"" in replies.single() && "\"__fromHost\":true" in replies.single())
        call("nope")
        assertTrue("Method not found: nope" in replies.last() && "-32601" in replies.last())
    }

    @Test fun nothingLeavesWithoutTheUser() {
        agree = false
        call("ui/message", """{"content":[{"type":"text","text":"hello"}]}""")
        call("ui/open-link", """{"url":"https://example.com"}""")
        assertEquals(2, asked.size)
        assertEquals(emptyList(), done)
        assertTrue(replies.all { "Declined by the user." in it })
        agree = true
        call("ui/message", """{"content":[{"type":"text","text":"hello"}]}""")
        assertEquals(listOf("send hello"), done)
    }

    @Test fun onlyWebLinksAndRealFiles() {
        call("ui/open-link", """{"url":"intent://x"}""")
        assertTrue("Only http(s) links can be opened." in replies.last())
        call("ui/download-file", """{"contents":[]}""")
        assertTrue("needs embedded resources" in replies.last())
        call("ui/download-file", """{"contents":[{"type":"resource","resource":{"uri":"file:///../../etc/passwd","text":"x"}}]}""")
        assertEquals("save passwd", done.last(), "a page cannot choose a folder")
    }

    @Test fun theScriptComesFirst() {
        val html = McpBridge.withShim("<!doctype html><html><head><title>x</title></head></html>")
        assertTrue(html.startsWith("<!doctype html><html><head><script>"))
        assertTrue(McpBridge.withShim("<p>x</p>").startsWith("<script>"))
    }

    @Test fun aLongTextIsReadInPiecesWithoutLoss() {
        val text = (1..900).joinToString(" ") { "Sentence $it." }
        val pieces = ReadAloud.split(text, 500)
        assertTrue(pieces.size > 5 && pieces.all { it.length <= 501 })
        assertEquals(text, pieces.joinToString(""))
    }
}
