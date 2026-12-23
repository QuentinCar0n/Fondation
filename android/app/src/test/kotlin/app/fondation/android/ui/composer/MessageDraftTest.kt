package app.fondation.android.ui.composer

import app.fondation.android.data.testSettings
import app.fondation.android.support.testDraft
import app.fondation.android.ui.attachments.ContextProblem
import app.fondation.android.ui.attachments.TextEchoes
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertTrue
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import uniffi.fondation_client_core.TurnAttachment
import uniffi.fondation_client_core.composerContextInfo
import uniffi.fondation_client_core.newComposerContext

@OptIn(ExperimentalCoroutinesApi::class)
class MessageDraftTest {
    private fun link(kind: String, environment: String? = null, hash: String? = null) =
        composerContextInfo(newComposerContext(kind).copy(title = "Release", environmentId = environment, attachmentHash = hash, name = "a.png")).link

    private fun TestScope.eventually(what: String, cond: () -> Boolean) {
        val end = System.nanoTime() + 5_000_000_000L
        while (!cond()) { testScheduler.advanceTimeBy(500); runCurrent(); check(System.nanoTime() < end) { what }; Thread.sleep(5) }
    }

    @Test fun aDraftSurvivesTheEndOfTheApp() = runTest {
        val settings = testSettings()
        val first = testDraft(backgroundScope, settings)
        eventually("ready") { true }
        Thread.sleep(50); runCurrent()
        first.set("half a thought")
        first.files.restore(listOf(TurnAttachment("h", "a.png", "image/png", 3uL)))
        eventually("saved") { uniffi.fondation_client_core.threadDraft(settings.state, "t1")?.attachments?.size == 1 }
        val again = testDraft(backgroundScope, settings)
        eventually("restored") { again.text.value == "half a thought" && again.files.state.value.ready.size == 1 }
        // Another place has a draft of its own.
        assertEquals("", testDraft(backgroundScope, settings, "t2").text.value)
    }

    @Test fun aLongPasteBecomesAFile() = runTest {
        val draft = testDraft(backgroundScope, null)
        draft.type("see ")
        assertEquals("see ", draft.type("see " + "a".repeat(40_000)))
        runCurrent()
        assertEquals("pasted-text.txt", draft.files.state.value.files.single().name)
        draft.type("see " + "b".repeat(40_000))
        runCurrent()
        assertEquals("pasted-text-2.txt", draft.files.state.value.files.last().name)
        draft.files.restore((1..98).map { TurnAttachment("h$it", "f$it", "text/plain", 1uL) })
        assertEquals("see ", draft.type("see " + "c".repeat(130_000)))
        assertTrue(draft.pasteTooLarge.value)
    }

    @Test fun contextLinksBecomeChips() = runTest {
        val draft = testDraft(backgroundScope, null, hasAsset = { it != "gone" })
        draft.type("look at ")
        assertEquals("look at", draft.type("look at ${link("thread", "env_1")}"))
        assertEquals("Release", draft.contexts.state.value.chips.single().label)
        runCurrent()
        assertEquals(null, draft.contexts.state.value.problem)
        draft.type("look at ${link("thread", "env_2")} ${link("image", hash = "gone")}")
        runCurrent()
        val problem = assertIs<ContextProblem.Partly>(draft.contexts.state.value.problem)
        assertEquals(listOf("Release"), problem.threads)
        assertTrue(problem.files)
        assertEquals(listOf(true, false, false), draft.contexts.state.value.chips.map { it.available })
        assertEquals(3, draft.contexts.links().lines().size)
        // Without its content a link says nothing: the paste is taken back.
        draft.set("")
        assertEquals("", draft.type("[Context: unavailable](fondation-context://v1/ctx_1)"))
        assertEquals(ContextProblem.Empty, draft.contexts.state.value.problem)
    }

    @Test fun whatWasTypedSinceStaysWhenAMessageLeavesOrComesBack() = runTest {
        val draft = testDraft(backgroundScope, null)
        draft.set("hello")
        val sent = draft.content()
        draft.set("hello you")
        draft.clear(sent)
        assertEquals("hello you", draft.text.value)
        draft.giveBack("before", emptyList())
        assertEquals("before\nhello you", draft.text.value)
        draft.startSkill()
        assertEquals("before\nhello you $", draft.text.value)
    }

    @Test fun anEchoDoesNotTakeBackALetter() {
        val echoes = TextEchoes()
        echoes.told("a"); echoes.told("ab"); echoes.told("abc")
        assertFalse(echoes.isNew("ab"))
        assertFalse(echoes.isNew("abc"))
        // The owner empties the field after the send.
        assertTrue(echoes.isNew(""))
        assertTrue(echoes.isNew("abc"))
    }
}
