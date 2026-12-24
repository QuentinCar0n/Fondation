package app.fondation.android.ui

import androidx.activity.ComponentActivity
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeUp
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FakeThread
import app.fondation.android.data.SampleThreads
import app.fondation.android.data.SettingKeys
import app.fondation.android.support.ShellHost
import app.fondation.android.support.Shots
import org.junit.After
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.ThreadView

/** Pictures of the thread, light and dark, to look at beside the iPhone and the iPad. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class ThreadShots {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @After fun fonts() = shell("settings put system font_scale 1.0")
    private fun shell(command: String) { InstrumentationRegistry.getInstrumentation().uiAutomation.executeShellCommand(command).close() }

    private fun open(client: FakeCoreClient, id: String, dark: Boolean, setup: ShellHost.() -> Unit = {}): ShellHost {
        val h = ShellHost(client)
        h.setup()
        h.shell.openThread(id)
        h.show(compose, dark)
        return h
    }

    private fun both(thread: () -> FakeThread, name: String, dark: Boolean, vararg keys: Pair<String, String>, setup: ShellHost.() -> Unit = {}) {
        val t = thread()
        open(SampleThreads.client(t), t.view.id, dark, setup)
        compose.waitUntil(10_000) { compose.onAllNodes(hasTestTag("fd.thread.view")).fetchSemanticsNodes().isNotEmpty() }
        val tone = if (dark) "dark" else "light"
        if (keys.isEmpty()) { settle(); Shots.screen("$name-$tone") }
        for ((key, part) in keys) {
            compose.onNode(hasTestTag("fd.thread.view")).performScrollToKey(key)
            settle()
            Shots.screen("$name-$part-$tone")
        }
    }

    private fun settle() { compose.waitForIdle(); Thread.sleep(600); compose.waitForIdle() }

    @Test fun talkDark() = both({ SampleThreads.talk }, "talk", true, "header" to "top", "slot:end" to "end")
    @Test fun talkLight() = both({ SampleThreads.talk }, "talk", false, "header" to "top", "slot:end" to "end")
    private val markdown = arrayOf("header" to "1", "long#1" to "2")
    @Test fun markdownDark() = both({ SampleThreads.markdown }, "markdown", true, *markdown)
    @Test fun markdownLight() = both({ SampleThreads.markdown }, "markdown", false, *markdown)
    private fun everyCard(dark: Boolean) {
        val t = SampleThreads.cards
        open(SampleThreads.client(t), t.view.id, dark)
        val list = hasTestTag("fd.thread.view")
        compose.waitUntil(10_000) { compose.onAllNodes(list).fetchSemanticsNodes().isNotEmpty() }
        val fold = SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Collapsed") and hasText("Worked", substring = true)
        compose.onNode(list).performScrollToKey("header")
        val tone = if (dark) "dark" else "light"
        for (n in 1..8) {
            settle()
            repeat(3) { compose.onAllNodes(fold).let { if (it.fetchSemanticsNodes().isNotEmpty()) { it.onFirst().performClick(); settle() } } }
            Shots.screen("cards-$n-$tone")
            val before = compose.onNode(list).fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange].value()
            compose.onNode(list).performTouchInput { swipeUp(centerY + 500f, centerY - 500f, 900) }
            compose.waitForIdle()
            if (compose.onNode(list).fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange].value() == before) break
        }
    }
    @Test fun cardsDark() = everyCard(true)
    @Test fun cardsLight() = everyCard(false)

    @Test fun runningSimple() = both({ SampleThreads.running({ it.command("npm test -- --coverage", exit = null) }) }, "running", true)
    @Test fun runningAdvanced() = both({ SampleThreads.running({ it.command("npm test -- --coverage", exit = null) }) }, "running-advanced", true) { settings.set(SettingKeys.UI_MODE, "advanced") }
    @Test fun runningLight() = both({ SampleThreads.running({ it.command("npm test -- --coverage", exit = null) }) }, "running-advanced", false) { settings.set(SettingKeys.UI_MODE, "advanced") }
    @Test fun emptyDark() = both({ FakeThread(ThreadView("empty", "p1", "A thread without a word", "idle", 5), emptyList()) }, "empty", true)
    @Test fun archivedLight() = both({ SampleThreads.talk.also { it.view = it.view.copy(archivedAtMs = 5L, settledAtMs = System.currentTimeMillis() - 7_200_000) } }, "archived", false)

    @Test fun largeText() {
        shell("settings put system font_scale 2.0")
        Thread.sleep(1_500)
        both({ SampleThreads.talk }, "talk-200", true, "header" to "top", "slot:end" to "end")
    }

    @Test fun offlineSkeleton() {
        val client = SampleThreads.client().apply { state = ConnectionState.OFFLINE; shellValue = null }
        open(client, "nothing", dark = true)
        compose.mainClock.advanceTimeBy(900)
        compose.waitForIdle()
        Shots.screen("skeleton-dark")
    }

    @Test fun menu() {
        val t = SampleThreads.talk
        open(SampleThreads.client(t), "t1", dark = true)
        compose.waitUntil(10_000) { compose.onAllNodes(hasText("50 runs", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        val more = hasContentDescription("Thread actions")
        if (compose.onAllNodes(more).fetchSemanticsNodes().isEmpty()) return
        compose.onAllNodes(more).onFirst().performClick()
        settle()
        Shots.screen("menu-dark")
    }
}
