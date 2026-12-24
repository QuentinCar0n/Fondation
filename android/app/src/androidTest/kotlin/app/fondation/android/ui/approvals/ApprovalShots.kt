package app.fondation.android.ui.approvals

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performScrollToKey
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeUp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import app.fondation.android.data.FakeThread
import app.fondation.android.data.SampleRequests
import app.fondation.android.data.SampleRequests.answering
import app.fondation.android.data.SampleThreads
import app.fondation.android.support.ShellHost
import app.fondation.android.support.Shots
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.shell.StackId
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Every card an agent asks with: what it does, and how it looks beside the iPhone and the iPad. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class ApprovalShots {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val list = hasTestTag("fd.thread.view")

    @After fun fonts() = shell("settings put system font_scale 1.0")
    private fun shell(command: String) { InstrumentationRegistry.getInstrumentation().uiAutomation.executeShellCommand(command).close() }
    private fun settle() { compose.waitForIdle(); Thread.sleep(500); compose.waitForIdle() }

    private fun open(thread: FakeThread, dark: Boolean, vararg bodies: Pair<String, String>): ShellHost {
        val client = SampleThreads.client(thread).apply { answering(*bodies, "/api/dispatch" to "{}", "/file" to "{}") }
        val h = ShellHost(client)
        h.shell.openThread(thread.view.id)
        h.show(compose, dark)
        compose.waitUntil(10_000) { compose.onAllNodes(list).fetchSemanticsNodes().isNotEmpty() }
        settle()
        return h
    }

    private fun tone(dark: Boolean) = if (dark) "dark" else "light"
    /** In the middle of the list: at its end a row stands behind the composer, which would take the tap. */
    private fun reach(node: androidx.compose.ui.test.SemanticsMatcher) = compose.onNode(node).also {
        it.performScrollTo()
        compose.onNode(list).performTouchInput { swipeUp(centerY + 300f, centerY - 300f, 700) }
        settle()
    }
    private fun at(key: String) { compose.onNode(list).performScrollToKey(key); settle() }

    private fun approvals(dark: Boolean) {
        open(SampleRequests.approvals, dark)
        at("header"); Shots.screen("approvals-top-${tone(dark)}")
        at("slot:end"); Shots.screen("approvals-end-${tone(dark)}")
    }
    @Test fun approvalsDark() = approvals(true)
    @Test fun approvalsLight() = approvals(false)

    @Test fun allowAnswersOnceAndTheMenuHoldsTheRest() {
        val h = open(SampleRequests.approval(), true)
        compose.onNode(hasTestTag("fd.approval.more")).performClick()
        listOf("Allow once", "Allow for this session", "Decline with a note…").forEach { compose.onNode(hasText(it)).assertIsDisplayed() }
        Shots.screen("approval-menu-dark")
        compose.onNode(hasText("Decline with a note…")).performClick()
        compose.onNode(hasTestTag("fd.approval.note")).performTextInput("Use the staging registry")
        Shots.screen("approval-note-dark")
        compose.onNode(hasText("Decline")).performClick()
        compose.waitUntil(5_000) { h.client.requests.any { it.startsWith("POST /api/dispatch") } }
        settle()
        compose.onNode(hasTestTag("fd.approval.approve")).assertIsNotEnabled()
        compose.onNode(hasTestTag("fd.approval.approve")).performClick()
        assertEquals(1, h.client.requests.count { it.startsWith("POST /api/dispatch") })
    }

    @Test fun largeTextStacksTheButtons() {
        shell("settings put system font_scale 2.0")
        Thread.sleep(1_500)
        open(SampleRequests.approval("rm -rf /etc/hosts"), true)
        at("slot:end")
        compose.onNode(hasText("More options")).assertExists()
        Shots.screen("approval-large-dark")
    }

    private fun question(dark: Boolean) {
        open(SampleRequests.question, dark)
        at("slot:end")
        compose.onNode(hasText("Submit answers")).assertIsNotEnabled()
        compose.onNode(hasText("PostgreSQL")).performClick()
        compose.onNode(hasText("Submit answers")).assertIsEnabled()
        settle()
        Shots.screen("question-${tone(dark)}")
        if (dark) {
            compose.onNode(hasContentDescription("Collapse user input")).performClick()
            settle()
            Shots.screen("question-folded-dark")
            compose.onNode(hasContentDescription("Expand user input, 1 question")).performClick()
            compose.onNode(hasText("Submit answers")).assertIsEnabled()
        }
    }
    @Test fun questionDark() = question(true)
    @Test fun questionLight() = question(false)

    private fun form(dark: Boolean) {
        open(SampleRequests.form, dark)
        compose.onNode(hasContentDescription("List, One row per setting")).performScrollTo().performClick()
        compose.onNode(hasContentDescription("Theme")).performScrollTo().performClick()
        compose.onNode(hasText("1 of 3 answered")).assertDoesNotExist()
        settle()
        at("header"); Shots.screen("form-top-${tone(dark)}")
        at("slot:end"); Shots.screen("form-end-${tone(dark)}")
        compose.onNode(hasContentDescription("Submit answers")).assertIsNotEnabled()
        if (dark) {
            compose.onNode(hasTestTag("fd.question.other") and hasContentDescription("Your answer")).performTextInput("Preferences")
            settle()
            compose.onNode(hasContentDescription("Submit answers")).assertIsEnabled()
        }
    }
    @Test fun formDark() = form(true)
    @Test fun formLight() = form(false)

    private val servers = "/api/mcp-servers" to """[{"name":"notion","enabled":true}]"""
    private fun others(dark: Boolean) {
        open(SampleRequests.others, dark, servers)
        at("header"); Shots.screen("others-1-${tone(dark)}")
        reach(hasTestTag("fd.feedback.conversation")).performClick()
        settle()
        Shots.screen("others-2-${tone(dark)}")
        at("slot:end"); Shots.screen("others-3-${tone(dark)}")
    }
    @Test fun othersDark() = others(true)
    @Test fun othersLight() = others(false)

    @Test fun thePlanSavesInTheProject() {
        val h = open(SampleRequests.others, true, servers)
        at("header")
        compose.onNode(hasText("Save to workspace")).performClick()
        settle()
        Shots.screen("plan-save-dark")
        compose.onNode(hasText("Save")).performClick()
        compose.waitUntil(5_000) { compose.onAllNodes(hasText("Plan saved to workspace")).fetchSemanticsNodes().isNotEmpty() }
        assertTrue(h.client.requests.any { it == "PUT /api/projects/p1/file" })
    }

    private fun sheets(dark: Boolean) {
        val h = open(SampleRequests.others, dark, servers, "/api/mcp-oauth/sign-in/start" to """{"authorization_url":"nothing://opens"}""", "/api/peers" to """[{"environment_id":"env_2","name":"Studio mini"}]""")
        compose.runOnUiThread { h.shell.open(Route.McpSignIn("others", "notion"), StackId.Chats) }
        settle()
        Shots.screen("mcp-sheet-${tone(dark)}")
        compose.onNode(hasTestTag("fd.mcp.open")).performClick()
        compose.waitUntil(5_000) { compose.onAllNodes(hasText("Couldn't find how to sign in to notion.")).fetchSemanticsNodes().isNotEmpty() }
        compose.runOnUiThread { h.shell.closeSheet() }
        settle()
        compose.runOnUiThread { h.shell.open(Route.LinkRequest("others", "l1"), StackId.Chats) }
        settle()
        Shots.screen("link-sheet-${tone(dark)}")
        compose.onNode(hasText("Another address…")).performClick()
        compose.onNode(hasTestTag("fd.link.address")).performTextInput("https://mini.example")
        settle()
        Shots.screen("link-sheet-address-${tone(dark)}")
    }
    @Test fun sheetsDark() = sheets(true)
    @Test fun sheetsLight() = sheets(false)

    private fun children(dark: Boolean) {
        val h = open(SampleThreads.talk, dark, "/child-requests" to SampleRequests.CHILDREN)
        compose.waitUntil(8_000) { compose.onAllNodes(hasTestTag("fd.child.requests")).fetchSemanticsNodes().isNotEmpty() }
        settle()
        Shots.screen("children-${tone(dark)}")
        compose.onNode(hasText("2.0")).performScrollTo()
        settle()
        Shots.screen("children-question-${tone(dark)}")
        compose.onNode(hasText("2.0")).performClick()
        compose.waitUntil(5_000) { h.client.requests.any { it.startsWith("POST /api/dispatch") } }
    }
    @Test fun childrenDark() = children(true)
    @Test fun childrenLight() = children(false)
}
