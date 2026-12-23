package app.fondation.android.ui.approvals

import app.fondation.android.R
import app.fondation.android.data.bool
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import app.fondation.android.ui.thread.UiText
import app.fondation.android.ui.thread.feed.FakeDaemon
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import uniffi.fondation_client_core.ApprovalVerb

/** The calls of the sign-in, of the links between machines and of the sub-agents. */
class RequestCallsTest {
    private val api = FakeDaemon()
    private fun last() = parseObject(api.calls.last().second)!!

    @Test fun signInOpensTheMachinesPageThenSendsThePastedAddress() = runTest {
        val mcp = McpSignIns(api)
        assertEquals(UiText.of(R.string.mcp_no_environment), assertIs<McpSignIns.Start.Failed>(mcp.start("notion")).why)
        api.answer("/api/mcp-oauth/sign-in/start", "{}")
        assertEquals(UiText.of(R.string.mcp_no_page, "notion"), assertIs<McpSignIns.Start.Failed>(mcp.start("notion")).why)
        // Only a web page opens: another scheme could start any app.
        api.answer("/api/mcp-oauth/sign-in/start", """{"authorization_url":"intent://x"}""")
        assertIs<McpSignIns.Start.Failed>(mcp.start("notion"))
        api.answer("/api/mcp-oauth/sign-in/start", """{"authorization_url":"https://auth.example/x"}""")
        assertEquals("https://auth.example/x", assertIs<McpSignIns.Start.Page>(mcp.start("notion")).url)

        api.answer("/api/mcp-oauth/sign-in/complete", """{"detail":"state mismatch"}""", 400)
        assertEquals(UiText.Raw("state mismatch"), mcp.finish("notion", "http://127.0.0.1/callback?code=1"))
        api.answer("/api/mcp-oauth/sign-in/complete", "{}")
        assertNull(mcp.finish("notion", "http://127.0.0.1/callback?code=1"))
        assertTrue(mcp.state("notion")!!.signedIn)
    }

    @Test fun turnOffKeepsTheSettingsOfTheServer() = runTest {
        val mcp = McpSignIns(api)
        api.answer("/api/mcp-servers", """[{"name":"notion","url":"https://mcp.example","headers":{"a":"b"},"enabled":true}]""")
        api.answer("/api/mcp-oauth/check", """{"name":"notion","sign_in":"signed-out"}""")
        mcp.check("notion")
        assertTrue(mcp.state("notion")!!.ownedByFondation)
        assertNull(mcp.turnOff("notion"))
        assertEquals("https://mcp.example", last().string("url"))
        assertEquals(false, last().bool("enabled"))
        assertTrue(mcp.state("notion")!!.turnedOff)
        // Another agent's own server is not one Fondation can turn off.
        mcp.check("linear")
        assertFalse(mcp.state("linear")!!.ownedByFondation)
    }

    @Test fun namesAreKeptOnePerLine() {
        assertEquals("a\nb", withName(withName("", "a"), "b"))
        assertEquals("a\nb", withName("a\nb", "a"))
        assertEquals(listOf("a", "b"), namesOf("a\n\nb"))
    }

    @Test fun aLinkNeedsTheWholePairingLinkAndCarriesTheAccess() = runTest {
        val links = LinkMachines(api)
        assertEquals(UiText.of(R.string.link_needs_whole_code), links.link("ABC123", null, "auto"))
        assertTrue(api.calls.isEmpty())
        val code = "fondation://pair?env=env_2&endpoint=https%3A%2F%2Fmini.example&pk=KEY#secret=s3cr"
        api.answer("/api/peers", """{"credential":"saved"}""")
        assertNull(links.link(code, null, "read-only"))
        assertEquals("env_2", last().string("environment_id"))
        assertEquals("https://mini.example", last().string("endpoint"))
        assertEquals("read-only", last().string("access"))
        assertEquals("s3cr", last().string("pairing_secret"))
        assertNull(links.link(code, " https://other.example ", "auto"))
        assertEquals("https://other.example", last().string("endpoint"))
        api.answer("/api/peers", """{"credential":"refused","detail":"link expired"}""")
        assertEquals(UiText.Raw("link expired"), links.link(code, null, "auto"))
    }

    @Test fun aLinkWaitsForTheOtherMachine() = runTest {
        val links = LinkMachines(api)
        val code = "fondation://pair?env=env_2&endpoint=https%3A%2F%2Fmini.example&pk=KEY#secret=s3cr"
        api.answer("/api/peers", """{"credential":"pending","request_id":"rq1","verification_code":"4821"}""", 202)
        val shown = links.link(code, null, "auto") { assertEquals("4821", it); api.answer("/api/peers", """{"credential":"saved"}""") }
        assertNull(shown)
        assertEquals("rq1", last().string("request_id"))
    }

    @Test fun subAgentsAreReadFromTheOldRouteTooAndAnsweredInTheirThread() = runTest {
        val children = ChildRequests("parent", api)
        val approval = """[{"thread_id":"c1","title":"[Reviewer] Fix tests","item":{"id":"i1","kind":{"type":"approval_request","request_id":"r1","title":"Run","command":"rm -rf build"}}}]"""
        api.answer("/api/threads/parent/child-approvals", approval)
        children.load()
        val request = children.list.single()
        assertEquals("Approval from Fix tests", request.title)
        api.answer("/api/threads/c1/child-approvals/r1", "", 500)
        children.approve(request, ApprovalVerb.ALLOW_SESSION)
        assertEquals("""{"decision":"acceptForSession"}""", api.calls.last().second)
        assertEquals("Failed to submit approval decision.", children.status(request).failure)

        val question = """[{"thread_id":"c1","title":"Fix tests","item":{"id":"i2","kind":{"type":"user_input_request","request_id":"r2","prompt":"Which branch?","options":["main","dev"]}}}]"""
        api.answer("/api/threads/parent/child-requests", question)
        children.load()
        assertFalse(children.answer(children.list.single(), "  "))
        api.answer("/api/dispatch", "{}")
        assertTrue(children.answer(children.list.single(), "main"))
        val command = parseObject(api.calls.last { it.first == "/api/dispatch" }.second)!!["command"] as JsonObject
        assertEquals("c1", command.string("thread_id"))
        // A page that cannot be read keeps the list.
        api.answer("/api/threads/parent/child-requests", "oops")
        api.answer("/api/threads/parent/child-approvals", "", 500)
        children.load()
        assertEquals(1, children.list.size)
    }

    @Test fun aCaptureIsReadFromTheCardsOfTheBotsOnly() = runTest {
        var reads = 0
        val read: suspend (String) -> Pair<Int, ByteArray?> = { reads++; 503 to null }
        assertEquals(Capture.Gone, loadCapture("/api/settings", { null }, read))
        assertEquals(0, reads)
        assertEquals(Capture.Unavailable, loadCapture("/api/bots/b1/cards/c1/preview", { null }, read))
        assertEquals(3, reads)
        assertEquals(Capture.Gone, loadCapture("/api/bots/b1/cards/c1/preview", { null }) { reads++; 404 to null })
        assertEquals(4, reads)
        assertEquals(Capture.Unavailable, loadCapture("/api/bots/b1/cards/c1/preview", { null }) { 200 to ByteArray(2) })
    }
}
