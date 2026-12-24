package app.fondation.android.ui.composer

import android.content.ClipData
import android.content.ClipboardManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import androidx.activity.ComponentActivity
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performTextClearance
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.withKeyDown
import androidx.compose.ui.test.pressKey
import androidx.compose.ui.input.key.Key
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import app.fondation.android.data.FakeThread
import app.fondation.android.data.SampleComposer
import app.fondation.android.data.SampleRequests.answering
import app.fondation.android.data.SampleThreads
import app.fondation.android.data.SettingKeys
import app.fondation.android.support.ShellHost
import app.fondation.android.support.Shots
import app.fondation.android.ui.attachments.LocalFile
import app.fondation.android.ui.attachments.ReadFiles
import app.fondation.android.ui.message.media.uriOf
import java.io.File
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.TurnAttachment
import uniffi.fondation_client_core.newComposerContext

/** The composer of a thread and the sheets behind it, beside the iPhone and the iPad. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class ComposerShots {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val field = hasTestTag("fd.composer.field")
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    @After fun fonts() = shell("settings put system font_scale 1.0")
    private fun shell(command: String) { InstrumentationRegistry.getInstrumentation().uiAutomation.executeShellCommand(command).close() }
    private fun settle(ms: Long = 500) { compose.waitForIdle(); Thread.sleep(ms); compose.waitForIdle() }
    private fun tone(dark: Boolean) = if (dark) "dark" else "light"
    private fun wait(what: SemanticsMatcher) = compose.waitUntil(8_000) { compose.onAllNodes(what).fetchSemanticsNodes().isNotEmpty() }

    private fun open(dark: Boolean, advanced: Boolean = false, online: Boolean = true, thread: FakeThread = SampleThreads.talk, vararg more: Pair<String, String>): ShellHost {
        val client = SampleThreads.client(thread).apply { answering(*more, *SampleComposer.routes); if (online) state = ConnectionState.ONLINE }
        val h = ShellHost(client)
        if (advanced) h.settings.set(SettingKeys.UI_MODE, "advanced")
        h.settings.set(ComposerKeys.MODEL, "claude-opus-5-6")
        h.shell.openThread(thread.view.id)
        h.show(compose, dark)
        wait(field)
        settle()
        return h
    }
    private fun draft(h: ShellHost, id: String = "t1") = h.graph.drafts.of(DraftKey(id))

    private fun picture(name: String, color: Int): LocalFile {
        val file = h().newFile()
        Bitmap.createBitmap(600, 400, Bitmap.Config.ARGB_8888).also { Canvas(it).drawColor(color) }.let { b -> file.outputStream().use { b.compress(Bitmap.CompressFormat.PNG, 90, it) } }
        return LocalFile(name, "image/png", file)
    }
    private lateinit var intake: app.fondation.android.ui.attachments.FileIntake
    private fun h() = intake

    private fun rest(dark: Boolean) {
        open(dark)
        Shots.screen("composer-${tone(dark)}")
        compose.onNode(field).performTextInput("Now measure it with a longer run, and tell me")
        settle()
        Shots.screen("composer-typed-${tone(dark)}")
    }
    @Test fun restDark() = rest(true)
    @Test fun restLight() = rest(false)

    @Test fun plusMenuAndPermissions() {
        val h = open(true, advanced = true)
        compose.onNode(hasTestTag("fd.composer.plus")).performClick()
        settle(); Shots.screen("plus-menu-dark")
        compose.onNode(hasTestTag("fd.composer.mode")).performClick()
        settle(); Shots.screen("permissions-dark")
        compose.onNode(hasText("Full access")).performClick()
        settle()
        wait(hasTestTag("fd.composer.risk"))
        Shots.screen("composer-risk-dark")
        compose.onNode(field).performTextInput("go")
        compose.onNode(hasTestTag("fd.composer.send")).performClick()
        compose.waitUntil(5_000) { h.client.box.sent.isNotEmpty() }
        assertEquals("full_access", h.client.box.sent.single().runtimeMode)
    }

    @Test fun menusOfTheField() {
        val h = open(true, advanced = true)
        for ((sign, name) in listOf("/" to "commands", "$" to "skills", "#" to "pulls", "@que" to "files", "```ru" to "languages")) {
            compose.onNode(field).performTextInput(sign)
            wait(hasTestTag("fd.composer.menu"))
            // The files are asked for a moment after the last letter.
            if (sign == "@que") wait(hasContentDescription("queue.rs"))
            settle(700)
            Shots.screen("menu-$name-dark")
            if (sign != "@que") compose.onNode(field).performTextClearance()
        }
        compose.onNode(hasContentDescription("queue.rs")).performClick()
        settle()
        assertEquals("@src/scheduler/queue.rs ", draft(h).text.value)
        compose.onNode(field).performTextClearance()
        compose.onNode(field).performTextInput("/usage")
        wait(hasContentDescription("/usage-limits"))
        compose.onNode(hasContentDescription("/usage-limits")).performClick()
        wait(hasTestTag("fd.composer.limits"))
        settle(); Shots.screen("limits-dark")
        assertEquals("", draft(h).text.value)
    }

    private fun files(dark: Boolean) {
        val h = open(dark)
        intake = h.graph.drafts.intake
        val d = draft(h)
        d.contexts.add(newComposerContext("terminal").copy(terminalLabel = "build", lineStart = 12, lineEnd = 40, text = "error[E0308]: mismatched types\n  --> src/main.rs:4:5"))
        d.files.restore(listOf(TurnAttachment("h1", "scheduler-notes.pdf", "application/pdf", 1_240_000uL), TurnAttachment("h2", "queue.rs", "text/x-rust", 8_200uL)))
        // The fake machine takes no file: the chip says so.
        d.files.take { ReadFiles(listOf(picture("desk.png", Color.rgb(90, 140, 200))), listOf("'video.mov' exceeds the 50 MB attachment limit.")) }
        wait(hasContentDescription("Retry uploading desk.png"))
        settle()
        Shots.screen("attachments-${tone(dark)}")
        compose.onNode(hasTestTag("fd.attachments")).performScrollToNode(hasContentDescription("build 12–40"))
        compose.onNode(hasContentDescription("build 12–40")).performClick()
        settle(800); Shots.screen("context-sheet-${tone(dark)}")
        compose.onNode(hasText("Remove from draft")).performClick()
        settle()
        assertTrue(d.contexts.state.value.chips.isEmpty())
    }
    @Test fun filesDark() = files(true)
    @Test fun filesLight() = files(false)

    @Test fun aPictureOfTheDraftOpensAndLeaves() {
        val h = open(true)
        intake = h.graph.drafts.intake
        h.client.threadCalls.files["/api/assets"] = "application/json" to """{"hash_blake3":"hp","filename":"desk.png","mime":"image/png","size_bytes":2400}""".encodeToByteArray()
        draft(h).files.take { ReadFiles(listOf(picture("desk.png", Color.rgb(200, 120, 60)))) }
        wait(hasContentDescription("Open desk.png"))
        compose.onNode(hasContentDescription("Open desk.png")).performClick()
        wait(hasTestTag("fd.attachment.preview"))
        settle(800); Shots.screen("preview-dark")
        compose.onNode(hasContentDescription("Remove from draft")).performClick()
        settle()
        assertTrue(draft(h).files.state.value.files.isEmpty())
    }

    private fun tray(dark: Boolean) {
        val h = open(dark)
        draft(h).ask(ComposerAction.Attach)
        wait(hasTestTag("fd.tray"))
        settle(1_000); Shots.screen("tray-${tone(dark)}")
        compose.onNode(hasContentDescription("Photo Library")).performClick()
        wait(hasTestTag("fd.tray.grid"))
        settle(800); Shots.screen("tray-grid-${tone(dark)}")
    }
    @Test fun trayDark() = tray(true)
    @Test fun trayLight() = tray(false)

    private fun sheet(dark: Boolean, advanced: Boolean, name: String) {
        val h = open(dark, advanced)
        compose.onNode(hasTestTag("fd.composer.model")).performClick()
        wait(hasTestTag("fd.models.list"))
        settle(1_000); Shots.screen("models-$name-${tone(dark)}")
        if (!advanced) { compose.onNode(hasTestTag("fd.models.more")).performClick(); settle(); Shots.screen("models-$name-all-${tone(dark)}"); return }
        compose.onNode(hasTestTag("fd.models.list")).performScrollToNode(hasText("Manage hidden models"))
        settle(); Shots.screen("models-$name-options-${tone(dark)}")
        compose.onNode(hasTestTag("fd.models.list")).performScrollToNode(hasTestTag("fd.model.claude-sonnet-5-5"))
        compose.onNode(hasTestTag("fd.model.claude-sonnet-5-5")).performClick()
        assertEquals("claude-opus-5-6", h.settings.text(ComposerKeys.MODEL))
        compose.onNode(hasTestTag("fd.models.done")).performClick()
        settle()
        assertEquals("claude-sonnet-5-5", h.settings.text(ComposerKeys.MODEL))
        assertTrue(h.client.requests.any { it == "PUT /api/kv/pref.models.recent" })
    }
    @Test fun fullSheetDark() = sheet(true, true, "full")
    @Test fun fullSheetLight() = sheet(false, true, "full")
    @Test fun simpleSheetDark() = sheet(true, false, "simple")

    @Test fun aRunningTurnQueuesOrStops() {
        val h = open(true, advanced = true, thread = SampleThreads.running({ it.command("npm test", exit = null) }))
        compose.onNode(hasTestTag("fd.composer.stop")).assertIsDisplayed()
        Shots.screen("composer-stop-dark")
        compose.onNode(field).performTextInput("Then run the linter")
        settle()
        compose.onNode(hasTestTag("fd.composer.send") and hasContentDescription("Queue")).performTouchInput { longClick() }
        settle(); Shots.screen("follow-up-dark")
        compose.onNode(hasText("Steer now")).performClick()
        compose.waitUntil(5_000) { h.client.box.sent.isNotEmpty() }
        assertEquals("steer", h.client.box.sent.single().followUp)
    }

    private fun waiting(dark: Boolean) {
        val h = open(dark)
        h.client.box.status = 500
        compose.onNode(field).performTextInput("Publish the package")
        compose.onNode(hasTestTag("fd.composer.send")).performClick()
        wait(hasText("Not sent · Tap to retry"))
        settle(800); Shots.screen("outbox-failed-${tone(dark)}")
        h.client.box.status = 200
        compose.onNode(hasTestTag("fd.message.outbox")).performClick()
        compose.waitUntil(5_000) { h.client.box.list.isEmpty() }
    }
    @Test fun waitingDark() = waiting(true)
    @Test fun waitingLight() = waiting(false)

    @Test fun noticesOverTheComposer() {
        val h = open(true, more = arrayOf("/api/managed-policy" to SampleComposer.POLICY))
        draft(h).mode.value = "full_access"
        wait(hasTestTag("fd.composer.policy"))
        compose.onNode(field).performTextInput("/feedback The answer stops in the middle")
        compose.onNode(hasTestTag("fd.composer.send")).performClick()
        wait(hasText("Copy ID"))
        settle(); Shots.screen("notices-dark")
        compose.onNode(hasText("Switch to Auto")).performClick()
        settle()
        assertEquals("auto", draft(h).mode.value)
    }

    @Test fun theKeysOfAKeyboard() {
        val h = open(true)
        compose.onNode(field).performClick()
        compose.onNode(field).performTextInput("one")
        compose.onNode(field).performKeyInput { pressKey(Key.Enter) }
        settle()
        assertTrue(h.client.box.sent.isEmpty())
        compose.onNode(field).performKeyInput { withKeyDown(Key.CtrlLeft) { pressKey(Key.Enter) } }
        compose.waitUntil(5_000) { h.client.box.sent.size == 1 }
        h.settings.set(ComposerKeys.ENTER_SENDS, true)
        compose.onNode(field).performTextInput("two")
        compose.onNode(field).performKeyInput { pressKey(Key.Enter) }
        compose.waitUntil(5_000) { h.client.box.sent.size == 2 }
        assertEquals("two", h.client.box.sent.last().text)
    }

    @Test fun aReadOnlyConnectionKeepsItsDraft() {
        open(true, more = arrayOf("/api/connection/scopes" to """{"scopes":["orchestration:read"]}"""))
        wait(hasText("This connection cannot control this task. You can still edit your draft."))
        compose.onNode(field).performTextInput("a note for later")
        compose.onNode(hasTestTag("fd.composer.send")).assertDoesNotExist()
        settle(); Shots.screen("composer-read-only-dark")
    }

    @Test fun largeText() {
        shell("settings put system font_scale 2.0")
        Thread.sleep(1_500)
        open(true, advanced = true)
        compose.onNode(field).performTextInput("A message of some length, with a large text")
        settle(); Shots.screen("composer-large-dark")
        compose.onNode(hasTestTag("fd.composer.model")).performClick()
        wait(hasTestTag("fd.models.list"))
        settle(800); Shots.screen("models-large-dark")
    }

    @Test fun aPictureOfTheClipboardIsPasted() {
        val h = open(true)
        val file = File(context.cacheDir, "shared/test").apply { mkdirs() }.resolve("shot.png")
        intake = h.graph.drafts.intake
        picture("x", Color.RED).file.copyTo(file, true)
        compose.runOnUiThread { context.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newUri(context.contentResolver, "shot", uriOf(context, file))) }
        compose.onNode(hasTestTag("fd.composer.plus")).performClick()
        compose.onNode(hasText("Paste")).performClick()
        wait(hasContentDescription("Retry uploading shot.png"))
    }
}
