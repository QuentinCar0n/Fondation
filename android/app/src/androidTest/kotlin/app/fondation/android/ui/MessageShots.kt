package app.fondation.android.ui

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import androidx.activity.ComponentActivity
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToKey
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeUp
import androidx.test.espresso.Espresso
import androidx.test.ext.junit.runners.AndroidJUnit4
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FakeThread
import app.fondation.android.data.SampleThreads
import app.fondation.android.support.ShellHost
import app.fondation.android.support.Shots
import java.io.ByteArrayOutputStream
import kotlinx.serialization.json.put
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.fondation_client_core.JsonResponse

/** Pictures of what opens from a message: menus, viewers, sheets, folds, and the lines around the thread. */
@RunWith(AndroidJUnit4::class)
class MessageShots {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private fun picture(width: Int, height: Int): ByteArray {
        val b = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        Canvas(b).apply { drawColor(Color.rgb(30, 60, 90)); val p = Paint().apply { color = Color.rgb(120, 200, 160) }; for (i in 0 until 8) drawRect(i * width / 8f + 12, height * (0.8f - i * 0.08f), (i + 1) * width / 8f - 12, height - 20f, p) }
        return ByteArrayOutputStream().also { b.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
    }

    private fun client(thread: FakeThread): FakeCoreClient = SampleThreads.client(thread).apply {
        threadCalls.files["chart.png"] = "image/png" to picture(1200, 700)
        threadCalls.sizes["chart.png"] = 1200 to 700
        threadCalls.files["shot.png"] = "image/png" to picture(600, 600)
    }

    private fun open(thread: FakeThread, dark: Boolean = true, setup: (FakeCoreClient) -> Unit = {}): ShellHost {
        val h = ShellHost(client(thread).also(setup))
        h.shell.openThread(thread.view.id)
        h.show(compose, dark)
        compose.waitUntil(10_000) { compose.onAllNodes(list).fetchSemanticsNodes().isNotEmpty() }
        settle()
        return h
    }

    private val list = hasTestTag("fd.thread.view")
    private fun settle() { compose.waitForIdle(); Thread.sleep(700); compose.waitForIdle() }
    private fun scrollTo(key: String) { compose.onNode(list).performScrollToKey(key); settle() }
    private fun shot(name: String) { settle(); Shots.screen(name) }
    private fun tap(text: String) { compose.onAllNodes(hasText(text, substring = true)).onFirst().performClick(); settle() }
    private fun tapLabel(text: String) { compose.onAllNodes(hasContentDescription(text)).onFirst().performClick(); settle() }
    private fun hold(text: String) { compose.onAllNodes(hasText(text, substring = true)).onFirst().performTouchInput { longClick() }; settle() }

    private fun walk(thread: FakeThread, name: String, dark: Boolean) {
        open(thread, dark)
        val fold = SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Collapsed")
        scrollTo("header")
        for (n in 1..7) {
            repeat(6) { compose.onAllNodes(fold).let { if (it.fetchSemanticsNodes().isNotEmpty()) runCatching { it.onFirst().performClick(); settle() } } }
            shot("$name-$n-${if (dark) "dark" else "light"}")
            val before = compose.onNode(list).fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange].value()
            compose.onNode(list).performTouchInput { swipeUp(centerY + 480f, centerY - 480f, 900) }
            compose.waitForIdle()
            if (compose.onNode(list).fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange].value() == before) break
        }
    }

    @Test fun mediaDark() = walk(SampleThreads.media, "media", true)
    @Test fun mediaLight() = walk(SampleThreads.media, "media", false)
    @Test fun foldsDark() = walk(SampleThreads.talk, "folds", true)

    @Test fun theViewerOfPictures() {
        open(SampleThreads.media)
        scrollTo("pictures")
        tapLabel("Runs per day")
        shot("viewer-dark")
        tapLabel("Media actions")
        shot("viewer-menu-dark")
    }

    @Test fun theMenusOfAMessage() {
        open(SampleThreads.talk)
        scrollTo("t1-7")
        hold("Yes, please.")
        shot("user-menu-dark")
        tap("Edit from here")
        shot("edit-from-here-dark")
    }

    @Test fun theMenuOfALinkAndOfATable() {
        open(SampleThreads.markdown, dark = false)
        scrollTo("long")
        val text = compose.onAllNodes(hasText("The test does not wait", substring = true)).onFirst()
        text.performTouchInput { longClick(androidx.compose.ui.geometry.Offset(width * 0.93f, height * 0.5f)) }
        shot("link-menu-light")
        Espresso.pressBack()
        settle()
        scrollTo("long#1")
        hold("11 to 50")
        shot("table-menu-light")
    }

    @Test fun aDiagramOnItsOwn() {
        open(SampleThreads.markdown)
        scrollTo("long#1")
        compose.onNode(list).performTouchInput { swipeUp(centerY + 200f, centerY - 200f, 600) }
        settle()
        compose.onAllNodes(SemanticsMatcher("opens the diagram") { it.config.getOrNull(androidx.compose.ui.semantics.SemanticsActions.OnClick)?.label == "Opens the diagram full screen" }).onFirst().performClick()
        shot("diagram-dark")
    }

    @Test fun theQuoteAndItsSheet() {
        val h = open(SampleThreads.talk)
        val custom = compose.onAllNodes(SemanticsMatcher.keyIsDefined(androidx.compose.ui.semantics.SemanticsActions.CustomActions)).fetchSemanticsNodes()
            .flatMap { it.config[androidx.compose.ui.semantics.SemanticsActions.CustomActions] }.first { it.label == "Reply to this response" }
        compose.runOnUiThread { custom.action() }
        compose.waitUntil(5_000) { compose.onAllNodes(hasTestTag("fd.composer.quote")).fetchSemanticsNodes().isNotEmpty() }
        Espresso.closeSoftKeyboard()
        shot("quote-chip-dark")
        tapLabel("Open quote")
        shot("quote-sheet-dark")
        assert(h.client.sendCalls.isEmpty())
    }

    private val setup = """{"phase":"running","setup_script_name":"bootstrap.sh","started_at_ms":${System.currentTimeMillis() - 14_000},"stages":[
        {"id":"fetch","status":"done","detail":"main"},{"id":"checkout","status":"done"},{"id":"submodules","status":"skipped"},
        {"id":"setup-script","status":"running","tail":["npm ci","added 812 packages","building the icons"]},{"id":"agent","status":"pending"}]}"""

    private fun FakeCoreClient.worktree(json: String) { requestImpl = { _, path, _ -> if (path.endsWith("/worktree-setup")) JsonResponse(200u, json, null, emptyList()) else JsonResponse(404u, null, null, emptyList()) } }

    @Test fun theWorktreeBeingPrepared() {
        open(SampleThreads.running({ it.command("npm ci", exit = null); it.item("user_message") { put("text", "Skip the slow ones."); put("is_steer", true) } })) { it.worktree(setup) }
        compose.waitUntil(8_000) { compose.onAllNodes(hasContentDescription("Worktree setup details")).fetchSemanticsNodes().isNotEmpty() }
        shot("worktree-dark")
        tapLabel("Worktree setup details")
        shot("worktree-sheet-dark")
    }

    @Test fun aWorktreeThatFailedAndASnooze() {
        val t = SampleThreads.running({ it.item("run_interrupt_result") { put("message", "The worktree could not be prepared.") } }, status = "idle")
        t.view = t.view.copy(snoozedUntilMs = System.currentTimeMillis() + 7_300_000)
        open(t, dark = false) { it.worktree(setup.replace("\"running\"", "\"failed\"").replace("\"started_at_ms\"", "\"error\":\"exit code 1\",\"started_at_ms\"")) }
        compose.waitUntil(8_000) { compose.onAllNodes(hasText("Worktree setup failed", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        shot("worktree-failed-snoozed-light")
    }

    @Test fun aFailedThreadSaysItAwayFromItsEnd() {
        val t = SampleThreads.long(30)
        t.view = t.view.copy(status = "failed", runId = "run30", runErrorCode = "auth", runErrorMessage = "x")
        t.put(app.fondation.android.data.FakeItem("err", 9_000, "run30", System.currentTimeMillis(), "error") { put("code", "auth"); put("message", "Not signed in"); put("provider_instance_id", "claude-default") })
        open(t)
        shot("failure-dark")
        repeat(3) { compose.onNode(list).performTouchInput { swipeDownBy() } }
        compose.waitUntil(8_000) { compose.onAllNodes(hasTestTag("fd.thread.statusLine")).fetchSemanticsNodes().isNotEmpty() }
        shot("status-strip-dark")
    }

    private fun androidx.compose.ui.test.TouchInjectionScope.swipeDownBy() { down(androidx.compose.ui.geometry.Offset(centerX, centerY - 300f)); moveBy(androidx.compose.ui.geometry.Offset(0f, 700f), 200); up() }
}
