package app.fondation.android.ui.approvals

import app.fondation.android.data.DaemonAnswer
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.MemoryStore
import app.fondation.android.data.long
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import app.fondation.android.ui.attachments.AssetUploads
import app.fondation.android.ui.attachments.LocalFile
import app.fondation.android.ui.attachments.ReadFiles
import app.fondation.android.ui.thread.UiText
import app.fondation.android.ui.thread.feed.FakeDaemon
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import uniffi.fondation_client_core.ApprovalVerb
import uniffi.fondation_client_core.TurnAttachment
import uniffi.fondation_client_core.requestQuestions
import uniffi.fondation_client_core.toggleQuestionOption

@OptIn(ExperimentalCoroutinesApi::class)
class ThreadRequestsTest {
    private val api = FakeDaemon()
    private var refreshes = 0
    private val uploads = AssetUploads { file, _ -> if (file.name.startsWith("bad")) null else TurnAttachment("hash-${file.name}", file.name, file.mime, 3uL) }

    private fun TestScope.requests() =
        ThreadRequests("t1", api, FondationRepository({ FakeCoreClient() }, backgroundScope, MemoryStore()), backgroundScope, uploads, { "p1" }) { refreshes++ }

    private fun command(at: Int = api.calls.lastIndex): JsonObject = parseObject(api.calls[at].second)!!["command"] as JsonObject
    private fun decision(at: Int = api.calls.lastIndex) = command(at)["decision"].toString()

    @Test fun eachVerbSendsTheWordOfTheCore() = runTest {
        api.answer("/api/dispatch", "{}")
        val r = requests()
        val sent = ApprovalVerb.entries.mapIndexed { i, verb -> r.approve("r$i", verb, " use rm -i "); runCurrent(); verb to decision() }.toMap()
        assertEquals("\"approve_once\"", sent[ApprovalVerb.ALLOW])
        assertEquals("\"approve_once\"", sent[ApprovalVerb.ALLOW_ONCE])
        assertEquals("\"approve_session\"", sent[ApprovalVerb.ALLOW_SESSION])
        assertEquals("\"approve_session\"", sent[ApprovalVerb.ALWAYS_ALLOW_APP])
        assertEquals("""{"deny":{"feedback":"use rm -i"}}""", sent[ApprovalVerb.DECLINE_WITH_NOTE])
        assertEquals("respond_approval", command().string("type"))
        assertEquals("t1", command().string("thread_id"))
        assertTrue(refreshes > 0)
    }

    @Test fun anAnswerGoesOnceAndTheButtonsComeBackWithoutNews() = runTest {
        api.answer("/api/dispatch", "{}")
        val r = requests()
        r.approve("r1", ApprovalVerb.ALLOW)
        r.approve("r1", ApprovalVerb.NOT_NOW)
        runCurrent()
        assertEquals(1, api.calls.size)
        // The machine said yes: the card waits for the item to change, then gives its buttons back.
        assertTrue(r.status("r1").sending)
        advanceTimeBy(15_100)
        assertEquals("No answer from your computer yet. Try again.", r.status("r1").failure)
        assertFalse(r.status("r1").sending)
    }

    @Test fun aRefusalShowsAtOnceWithItsReason() = runTest {
        api.answer("/api/dispatch", "policy says no", 409)
        val r = requests()
        r.approve("r1", ApprovalVerb.ALLOW)
        r.approve("r2", ApprovalVerb.NOT_NOW)
        runCurrent()
        assertEquals("Couldn't approve the request. policy says no", r.status("r1").failure)
        assertEquals("Couldn't decline the request. policy says no", r.status("r2").failure)
        // An older timer does not touch the answer given again.
        api.answer("/api/dispatch", "{}")
        advanceTimeBy(14_000)
        r.approve("r1", ApprovalVerb.ALLOW)
        advanceTimeBy(2_000)
        assertTrue(r.status("r1").sending)
    }

    @Test fun noAnswerAtAllSaysTheMachineIsNotReached() = runTest {
        val r = requests()
        r.approve("r1", ApprovalVerb.ALLOW)
        runCurrent()
        assertTrue(assertNotNull(r.status("r1").failure).startsWith("Couldn't approve the request. Your computer can't be reached."))
    }

    @Test fun anAnswerTakesItsFilesAndARefusalGivesThemBack() = runTest {
        val r = requests()
        r.files.add("r1") { ReadFiles(listOf(LocalFile("a.png", "image/png", File("a")), LocalFile("bad.pdf", "application/pdf", File("b"))), listOf("'c' could not be read")) }
        assertTrue(r.files.uploading("r1"))
        runCurrent()
        assertFalse(r.files.uploading("r1"))
        assertEquals(listOf("a.png"), r.files.of("r1").map { it.filename })
        assertEquals(2, r.files.failure!!.reasons.size)
        assertEquals(UiText.Raw("'c' could not be read"), r.files.failure!!.reasons.first())

        api.answer("/api/dispatch", "", 500)
        val files = r.files.take("r1")
        assertTrue(r.answer("r1", "Both", files) { r.files.giveBack("r1", files) })
        runCurrent()
        assertEquals("Both", command().string("answer"))
        assertEquals("hash-a.png", ((command()["attachments"] as JsonArray).single() as JsonObject).string("hash_blake3"))
        assertEquals(3L, ((command()["attachments"] as JsonArray).single() as JsonObject).long("size_bytes"))
        assertEquals(listOf("a.png"), r.files.of("r1").map { it.filename })
        // A dismissal carries no file.
        r.answer("r2", "", files)
        runCurrent()
        assertTrue((command()["attachments"] as JsonArray).isEmpty())
    }

    @Test fun aFormSendsOneAnswerPerQuestion() = runTest {
        api.answer("/api/dispatch", "{}")
        val r = requests()
        val questions = requestQuestions("""{"type":"user_input_request","questions":[{"id":"q1","question":"Which?","options":[{"label":"A"},{"label":"B"}],"required":true}]}""")
        r.answerForm("r1", questions, emptyMap())
        runCurrent()
        assertTrue(api.calls.isEmpty())
        r.answerForm("r1", questions, mapOf("q1" to toggleQuestionOption(questions[0], null, "B")))
        runCurrent()
        assertEquals("""{"q1":"B"}""", command()["answers"].toString())
        r.dismissForm("r2")
        runCurrent()
        assertEquals("dismiss_user_input", command().string("type"))
    }

    @Test fun savingAPlanSaysWhyItFailed() = runTest {
        val r = requests()
        api.answer("/api/projects/p1/file", "{}")
        assertNull(r.saveFile("docs/plan.md", "# Plan\n"))
        assertEquals("docs/plan.md", parseObject(api.calls.last().second)?.string("path"))
        api.answer("/api/projects/p1/file", """{"error":"outside the project"}""", 400)
        assertEquals("outside the project", r.saveFile("../x", ""))
        api.answer("/api/projects/p1/file", "", 500)
        assertEquals("HTTP 500", r.saveFile("x", ""))
    }

    @Test fun aMoveStartsOnItsOwnRoute() = runTest {
        val r = requests()
        api.answer("/api/threads/t1/handoff", "{}")
        assertNull(r.startMove("env_2", addProject = true, "no"))
        assertEquals("""{"environment_id":"env_2","add_project":true}""", api.calls.last().second)
        api.answer("/api/threads/t1/handoff", "Studio mini does not answer.", 502)
        assertEquals("Studio mini does not answer.", r.startMove("env_2", false, "no"))
        api.answer("/api/threads/t1/handoff", "", 503)
        assertEquals("no", r.startMove("env_2", false, "no"))
    }
}
