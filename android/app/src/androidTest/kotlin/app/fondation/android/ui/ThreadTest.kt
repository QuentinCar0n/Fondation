package app.fondation.android.ui

import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import androidx.activity.ComponentActivity
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToKey
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FakeItem
import app.fondation.android.data.SampleThreads
import app.fondation.android.support.ShellHost
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.thread.feed.ThreadKeys
import app.fondation.android.ui.thread.rows.UserRow
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.JsonResponse
import uniffi.fondation_client_core.TimelineCard

/** The thread under a finger, on a device. */
@RunWith(AndroidJUnit4::class)
class ThreadTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private fun open(client: FakeCoreClient, id: String, extra: List<Area> = emptyList(), setup: ShellHost.() -> Unit = {}): ShellHost {
        val h = ShellHost(client, extra = extra)
        h.setup()
        h.shell.openThread(id)
        h.show(compose, dark = true)
        return h
    }

    private fun shown(text: String) = compose.onAllNodes(hasText(text, substring = true)).fetchSemanticsNodes().isNotEmpty()
    private fun waitFor(text: String) = compose.waitUntil("\"$text\" on screen", 10_000) { shown(text) }
    private fun waitGone(text: String) = compose.waitUntil("\"$text\" gone", 10_000) { !shown(text) }
    private fun label(text: String) = compose.onNode(hasContentDescription(text))
    private fun waitLabel(text: String) = compose.waitUntil("\"$text\" there", 10_000) { compose.onAllNodes(hasContentDescription(text)).fetchSemanticsNodes().isNotEmpty() }
    private val list get() = compose.onNode(hasTestTag("fd.thread.view"))
    private fun up() { list.performTouchInput { swipeDown(centerY - 400f, centerY + 400f, 300) }; compose.waitForIdle() }

    private fun later(n: Long, text: String, type: String = "assistant_message", streaming: Boolean = false, id: String = "new$n") =
        FakeItem(id, 10_000 + n, "late$n", System.currentTimeMillis(), type) { put("text", text); put("streaming", streaming) }

    @Test fun aLongThreadOpensAtItsEndAndCountsWhatComesBelow() {
        val t = SampleThreads.long(60)
        val h = open(SampleThreads.client(t), "long")
        waitFor("Answer number 59")
        up(); up()
        waitLabel("Scroll to end")
        t.put(later(1, "Something new at the end"))
        h.observer.onEvent(ClientEvent.TimelineDelta("long"))
        waitLabel("1 new message. Scroll to end")
        t.put(later(2, "And a second thing"))
        h.observer.onEvent(ClientEvent.TimelineDelta("long"))
        waitLabel("2 new messages. Scroll to end")
        assertTrue("the reader was not moved", !shown("And a second thing"))
        label("2 new messages. Scroll to end").performClick()
        waitFor("And a second thing")
    }

    @Test fun theEndIsHeldWhileAReplyGrowsAndTheOtherRowsAreNotDrawnAgain() {
        val drawn = AtomicInteger()
        val counting = Area("count") {
            timelineRow("counted", order = 1, matches = { it is TimelineCard.User }) { e, a -> SideEffect { drawn.incrementAndGet() }; UserRow(e, (e.card as TimelineCard.User).message, a) }
        }
        val t = SampleThreads.running({ it.reply("Start.", id = "live", streaming = true) })
        val h = open(SampleThreads.client(t), "run", listOf(counting))
        waitFor("Start.")
        compose.waitForIdle()
        val before = drawn.get()
        var bytes = 6L
        repeat(40) { n ->
            val more = "\n\nLine $n of the reply being written."
            t.append("live", bytes, more)
            bytes += more.length
            h.observer.onEvent(ClientEvent.TimelineDelta("run"))
            Thread.sleep(45)
            compose.waitForIdle()
        }
        waitFor("Line 39 of the reply")
        compose.onNode(hasText("Line 39 of the reply", substring = true)).assertIsDisplayed()
        // The row left the screen while the reply grew; until then it was never drawn again.
        assertEquals(before, drawn.get())
    }

    @Test fun earlierActivityJoinsWithoutMovingWhatIsRead() {
        val t = SampleThreads.long(turns = 8, earlier = 20)
        val h = open(SampleThreads.client(t), "long")
        waitFor("Answer number 27")
        list.performScrollToKey("header")
        waitFor("Question number 20,")
        fun top() = compose.onNode(hasText("Question number 20,", substring = true)).fetchSemanticsNode().boundsInRoot.top
        val before = top()
        label("Load earlier activity").performClick()
        compose.waitUntil(5_000) { h.client.threadCalls.earlierLoads.isNotEmpty() }
        h.observer.onEvent(ClientEvent.TimelineDelta("long"))
        compose.waitUntil(10_000) { compose.onAllNodes(hasContentDescription("Load earlier activity")).fetchSemanticsNodes().isEmpty() }
        compose.waitForIdle()
        assertEquals(before, top(), 2f)
        up(); up()
        waitFor("Answer number 1")
    }

    @Test fun aThreadCanOpenAtTheLastMessageOfTheUser() {
        val t = SampleThreads.long(30).also { it.put(later(1, (1..60).joinToString("\n\n") { "Paragraph $it of a very long answer." })) }
        open(SampleThreads.client(t), "long") { settings.set(ThreadKeys.OPEN_AT_LAST_MESSAGE, true) }
        waitFor("Question number 29,")
        compose.onNode(hasText("Question number 29,", substring = true)).assertIsDisplayed()
    }

    @Test fun foldsOpenAndCloseUnderATap() {
        open(SampleThreads.client(SampleThreads.talk), "t1")
        waitFor("Ran 1 command")
        compose.onNode(hasText("Ran 1 command", substring = true)).performClick()
        waitFor("npm test -- login --repeat 50")
        compose.onNode(hasText("Ran 1 command", substring = true)).performClick()
        waitGone("npm test -- login --repeat 50")
    }

    @Test fun aLongMessageShowsWhole() {
        open(SampleThreads.client(SampleThreads.cards), "cards")
        waitFor("usage limit")
        list.performScrollToKey("header")
        waitFor("Show full message")
        compose.onNode(hasText("Show full message")).performClick()
        waitFor("Show less")
    }

    /** The items of the floating menu of the system, which is another window. */
    private fun systemMenu(text: String): AccessibilityNodeInfo? {
        val ui = InstrumentationRegistry.getInstrumentation().uiAutomation
        ui.serviceInfo = ui.serviceInfo.apply { flags = flags or android.accessibilityservice.AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS }
        fun find(n: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            if (n == null) return null
            if (n.text?.toString() == text || n.contentDescription?.toString() == text) return n
            for (i in 0 until n.childCount) find(n.getChild(i))?.let { return it }
            return null
        }
        return ui.windows.filter { it.type == AccessibilityWindowInfo.TYPE_APPLICATION || it.type == AccessibilityWindowInfo.TYPE_SYSTEM }.firstNotNullOfOrNull { find(it.root) }
    }

    private fun choose(text: String) {
        var node: AccessibilityNodeInfo? = null
        val end = System.currentTimeMillis() + 25_000
        var tries = 0
        while (node == null && System.currentTimeMillis() < end) {
            Thread.sleep(400)
            node = systemMenu(text)
            // The second page of the menu, now and then: each press turns the page.
            if (node == null && ++tries % 8 == 0) systemMenu("More options")?.let(::press)
        }
        press(checkNotNull(node) { "no \"$text\" in the menu of the selection" })
        compose.waitForIdle()
    }

    private fun press(node: AccessibilityNodeInfo) {
        var n: AccessibilityNodeInfo? = node
        while (n != null && !n.isClickable) n = n.parent
        n?.performAction(AccessibilityNodeInfo.ACTION_CLICK)
    }

    @Test fun aWordOfAReplyIsCitedAndItsMessageFoundAgain() {
        val h = open(SampleThreads.client(SampleThreads.talk), "t1")
        waitFor("I can add this wait")
        compose.onNode(hasText("I can add this wait", substring = true), useUnmergedTree = true).performTouchInput { longClick(androidx.compose.ui.geometry.Offset(width * 0.7f, centerY)) }
        choose("Cite")
        // A short word stands several times in the reply: the app asks which one.
        compose.waitUntil(8_000) { shown("Occurrence 1 of") || compose.onAllNodes(hasContentDescription("Open quote")).fetchSemanticsNodes().isNotEmpty() }
        if (shown("Occurrence 1 of")) compose.onNode(hasText("Occurrence 1 of", substring = true)).performClick()
        waitLabel("Open quote")
        label("Open quote").performClick()
        waitFor("Go to message")
        compose.onNode(hasText("Go to message")).performClick()
        waitGone("Go to message")
        compose.onNode(androidx.compose.ui.test.hasSetTextAction()).performTextInput("Why?")
        compose.onNode(hasTestTag("fd.composer.send")).performClick()
        compose.waitUntil(5_000) { h.client.box.sent.isNotEmpty() }
        assertTrue(h.client.box.sent.single().text.startsWith("[Assistant quote](fondation-citation://v1/"))
        compose.waitUntil(5_000) { compose.onAllNodes(hasContentDescription("Open quote")).fetchSemanticsNodes().isEmpty() }
    }

    @Test fun olderRepliesKeepTheirActionsForTalkBack() {
        open(SampleThreads.client(SampleThreads.talk), "t1")
        waitFor("I can add this wait")
        val actions = compose.onAllNodes(androidx.compose.ui.test.SemanticsMatcher.keyIsDefined(androidx.compose.ui.semantics.SemanticsActions.CustomActions)).fetchSemanticsNodes()
            .flatMap { it.config[androidx.compose.ui.semantics.SemanticsActions.CustomActions] }.map { it.label }
        assertTrue("$actions", actions.containsAll(listOf("Copy message", "Share response", "Fork from this response", "Read aloud", "Reply to this response")))
    }

    @Test fun theMenuRenamesAndSaysWhatTheMachineRefuses() {
        assumeTrue(compose.activity.resources.configuration.smallestScreenWidthDp < 600)
        val bodies = CopyOnWriteArrayList<String>()
        val client = SampleThreads.client(SampleThreads.talk)
        client.requestImpl = { _, path, body -> if (path == "/api/dispatch") { bodies += body.orEmpty(); JsonResponse(409u, "Not now", null, emptyList()) } else JsonResponse(404u, null, null, emptyList()) }
        open(client, "t1")
        waitFor("50 runs")
        label("Thread actions").performClick()
        compose.onNode(hasText("Rename")).performClick()
        waitFor("Rename Chat")
        compose.onNode(hasContentDescription("Chat title")).performTextInput("New name")
        compose.onAllNodes(hasText("Rename")).onFirst().performClick()
        waitFor("Could not update thread")
        waitFor("Not now")
        assertTrue(bodies.first(), "\"title\":\"New name\"" in bodies.first())
    }

    @Test fun stopShowsThatItWaitsForTheAgent() {
        val client = SampleThreads.client(SampleThreads.running({ it.command("sleep 100", exit = null) }))
        client.requestImpl = { _, path, _ -> if (path == "/api/shell/agent-alive") JsonResponse(200u, "{\"alive\":true}", null, emptyList()) else JsonResponse(404u, null, null, emptyList()) }
        open(client, "run")
        waitFor("Run the whole suite")
        label("Stop agent").performClick()
        waitFor("Stopping")
        assertEquals(listOf("run"), client.interrupts.toList())
        compose.waitUntil(15_000) { shown("Not responding to Stop") }
        label("Force stop the agent").performClick()
        waitFor("Force stop the agent?")
    }

    @Test fun aLoadThatFailsSaysWhyAndTriesAgain() {
        val client = SampleThreads.client().apply { openFailure = uniffi.fondation_client_core.ClientException.Server(500u, "database is locked"); shellValue = null }
        open(client, "t9")
        waitFor("Couldn't load this chat")
        waitFor("database is locked")
        assertTrue(client.openedThreads.size >= 3)
    }

    @Test fun aThreadNobodyKnowsHasItsScreen() {
        val client = SampleThreads.client().apply { openFailure = uniffi.fondation_client_core.ClientException.Server(404u, "no such thread") }
        open(client, "gone")
        waitFor("Thread not found")
        waitFor("Reconnect")
    }

    @Test fun aSecretNeverStaysOnThePhone() {
        val sent = CopyOnWriteArrayList<String>()
        val thread = SampleThreads.cards
        val client = SampleThreads.client(thread)
        client.requestImpl = { _, path, body -> if (path.endsWith("/secret")) { sent += body.orEmpty(); JsonResponse(200u, "{}", null, emptyList()) } else JsonResponse(404u, null, null, emptyList()) }
        val h = open(client, "cards")
        waitFor("usage limit")
        list.performScrollToKey("cards-14")
        waitFor("npm token")
        compose.onAllNodes(hasTestTag("secretField_value")).onFirst().performTextInput("s3cret")
        val field = compose.onAllNodes(hasTestTag("secretField_value")).onFirst().fetchSemanticsNode().config
        assertTrue("hidden", field.contains(androidx.compose.ui.semantics.SemanticsProperties.Password))
        assertTrue("s3cret" !in field[androidx.compose.ui.semantics.SemanticsProperties.EditableText].text)
        compose.onNode(hasTestTag("secretRequestSave")).performClick()
        compose.waitUntil(5_000) { sent.isNotEmpty() }
        assertTrue("s3cret" in sent.single())
        waitFor("Paste the secret")
        thread.put(FakeItem("cards-14", 14, "run2", System.currentTimeMillis() + 86_400_000, "secret_request") { put("request_id", "s1"); put("label", "npm token"); put("answered", true) })
        h.observer.onEvent(ClientEvent.TimelineDelta("cards"))
        waitFor("Saved securely")
    }

}
