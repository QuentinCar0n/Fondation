package app.fondation.android.ui.chats

import androidx.activity.ComponentActivity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasScrollToNodeAction
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipe
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.SampleData
import app.fondation.android.data.SettingKeys
import app.fondation.android.support.ShellHost
import app.fondation.android.support.Shots
import app.fondation.android.ui.components.NO_PROJECT_ID
import app.fondation.android.ui.shell.Route
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import uniffi.fondation_client_core.JsonResponse
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.ThreadView

/** A machine with a chat in each state, for the list and its pictures. */
internal fun chatsClient(): FakeCoreClient = SampleData.client().apply {
    val now = System.currentTimeMillis()
    val min = 60_000L
    fun t(id: String, project: String, title: String, status: String, ago: Long) = ThreadView(id, project, title, status, now - ago * min)
    shellValue = SampleData.shell.copy(
        projects = SampleData.shell.projects + ProjectView("p3", "Design tokens", "/Users/dev/src/tokens") + ProjectView(NO_PROJECT_ID, "No project", "/Users/dev"),
        activeThreads = listOf(
            t("t1", "p1", "Fix the flaky login test", "awaiting_input", 3),
            t("t2", "p1", "Move the settings to the new store", "running", 1).copy(runStartedAtMs = now - 4 * min),
            t("t3", "p1", "Why is the build slow on Mondays?", "failed", 75).copy(runErrorMessage = "The network connection was lost"),
            t("t5", "p1", "Rename the build scripts", "idle", 2_000),
            t("t4", "p2", "Summary of the scheduler chapter", "completed", 40).copy(unread = true),
            t("t6", "p3", "Contrast of the muted text", "paused_usage_limit", 90),
            t("t7", NO_PROJECT_ID, "Plan the trip to Lyon", "idle", 25),
            t("t8", NO_PROJECT_ID, "Recipe for a sourdough bread that rises overnight in the fridge", "idle", 900),
            t("t9", "p1", "Release checklist", "idle", 10).copy(pinned = true),
            t("t10", "p2", "Read the paper on schedulers", "idle", 10).copy(snoozedUntilMs = now + 180 * min),
        ),
        settledCount = 1u,
    )
    requestImpl = { _, path, _ ->
        val body = when (path) {
            "/api/thread-links" -> """[{"thread_id":"t1","url":"https://github.com/o/r/issues/7","number":7}]"""
            "/api/threads/archived" -> """{"thread_ids":["a1"],"threads":[${archived("a1", "Old login experiments", now - 3_000 * min)},${archived("a2", "Colors of the first draft", now - 9_000 * min)}]}"""
            "/api/shell/archived" -> "[${archived("s1", "Upgrade the linter", now - 600 * min)}]"
            "/api/dispatch" -> "{}"
            "/api/search" -> "[]"
            else -> null
        }
        JsonResponse(if (body == null) 404u else 200u, body, null, emptyList())
    }
}

private fun archived(id: String, title: String, at: Long) =
    """{"id":"$id","title":"$title","project_id":"p1","provider_instance_id":"claude-default","branch":"main","updated_at_ms":$at,"archived_at_ms":$at,"settled_at_ms":$at,
      "diff_added":0,"diff_removed":0,"interaction_mode":"default","is_side_chat":false,"last_seq":1,"pending_approvals":0,"pinned":false,"queued_turns":0,"run_state":{"kind":"idle"},"runtime_mode":"auto"}"""

class ChatsScreenTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val client = chatsClient()

    private fun host(dark: Boolean? = null, before: ShellHost.() -> Unit = {}) = ShellHost(client).apply { shell.setListOpen(true); before(); show(compose, dark) }
        .also { waitFor("Fix the flaky login test") }

    private fun waitFor(s: String) = compose.waitUntil(5_000) { compose.onAllNodes(hasText(s, substring = true)).fetchSemanticsNodes().isNotEmpty() }
    private fun row(title: String) = compose.onNode(hasContentDescription(title, substring = true) and androidx.compose.ui.test.SemanticsMatcher.keyIsDefined(SemanticsActions.CustomActions))
    private fun scrollTo(s: String) = compose.onAllNodes(hasScrollToNodeAction() and androidx.compose.ui.test.SemanticsMatcher.keyIsDefined(androidx.compose.ui.semantics.SemanticsProperties.VerticalScrollAxisRange)).onFirst().performScrollToNode(hasText(s))
    private fun advanced(h: ShellHost) = h.settings.set(SettingKeys.UI_MODE, "advanced")
    private fun sent(part: String) = compose.waitUntil(5_000) { client.requests.any { part in it } }

    @Test fun sectionsAndStatesAreSpoken() {
        host()
        row("Fix the flaky login test, Needs you").assertIsDisplayed()
        row("Move the settings to the new store, Working").assertIsDisplayed()
        // The project has a fourth chat: three show, the rest opens with "Show all".
        scrollTo("Show all 4")
        compose.onNodeWithText("Show all 4").performClick()
        waitFor("Rename the build scripts")
        compose.onNodeWithContentDescription("Clear filter").performClick()
        compose.waitUntil(5_000) { compose.onAllNodes(hasContentDescription("Clear filter")).fetchSemanticsNodes().isEmpty() }
        scrollTo("Upgrade the linter")
        compose.waitForIdle()
        compose.onNodeWithText("Upgrade the linter").assertIsDisplayed()
    }

    @Test fun aLongSwipeActsAndAShortOneDoesNot() {
        host()
        val row = row("Move the settings")
        row.performTouchInput { swipe(centerLeft, centerRight, 300) }
        sent("POST /api/dispatch")
        assertEquals(1, client.requests.count { "POST /api/dispatch" in it })
        // A short swipe only shows the buttons.
        row("Fix the flaky login test").performTouchInput { swipe(center, center.copy(x = center.x - width * 0.25f), 300) }
        compose.waitForIdle()
        assertEquals(1, client.requests.count { "POST /api/dispatch" in it })
    }

    @Test fun everySwipeButtonIsAnActionForTalkBack() {
        val h = host()
        advanced(h)
        compose.waitForIdle()
        fun actions(title: String) = row(title).fetchSemanticsNode().config.getOrNull(SemanticsActions.CustomActions).orEmpty().map { it.label }
        compose.waitUntil(5_000) { "Settle Why is the build slow on Mondays?" in actions("Why is the build slow") }
        assertEquals(
            listOf("Settle Why is the build slow on Mondays?", "Archive Why is the build slow on Mondays?", "Choose when to snooze Why is the build slow on Mondays?"),
            actions("Why is the build slow"),
        )
        // A thread at work cannot be archived.
        assertTrue(actions("Move the settings").none { it.startsWith("Archive") })
        assertTrue("Open issue #7" in actions("Fix the flaky login test"))
    }

    @Test fun theMenuRenamesAndSettles() {
        val h = host()
        advanced(h)
        compose.waitForIdle()
        row("Why is the build slow").performTouchInput { longClick() }
        compose.onNodeWithText("Rename").performClick()
        compose.onNodeWithText("Rename thread").assertIsDisplayed()
        compose.onNodeWithText("Cancel").performClick()
        row("Why is the build slow").performTouchInput { longClick() }
        compose.onNodeWithText("Settle").performClick()
        waitFor("Settled thread")
        compose.onNodeWithText("Undo").performClick()
        compose.waitUntil(5_000) { client.requests.count { "POST /api/dispatch" in it } == 2 }
    }

    @Test fun aSearchWithoutResultSaysSo() {
        host()
        compose.onNodeWithContentDescription(if (Shots.device == "phone") "Search" else "Search threads").performClick()
        compose.onNode(hasSetTextAction() and hasContentDescription("Search", substring = true)).performTextInput("zebra")
        waitFor("No threads matching \"zebra\".")
    }

    @Test fun picturesDark() = pictures("dark")
    @Test fun picturesLight() = pictures("light")

    private fun pictures(look: String) {
        val h = host { settings.set(SettingKeys.COLOR_SCHEME, look) }
        fun shot(name: String, move: () -> Unit = {}) { move(); compose.waitForIdle(); Thread.sleep(500); Shots.screen("chats-$name-$look") }
        shot("list")
        shot("list-end") { scrollTo("Upgrade the linter") }
        compose.onAllNodes(hasScrollToNodeAction() and androidx.compose.ui.test.SemanticsMatcher.keyIsDefined(androidx.compose.ui.semantics.SemanticsProperties.VerticalScrollAxisRange)).onFirst().performScrollToNode(hasText("Fix the flaky login test"))
        row("Fix the flaky login test").performTouchInput { swipe(center, center.copy(x = center.x - width * 0.3f), 400) }
        shot("swipe")
        advanced(h)
        compose.waitForIdle()
        row("Why is the build slow").performTouchInput { longClick() }
        shot("menu")
        compose.onNodeWithText("Snooze").performClick()
        shot("menu-snooze")
        compose.onNodeWithText("Custom…").performClick()
        shot("custom-snooze")
        compose.onNodeWithContentDescription("Cancel custom snooze").performClick()
        compose.waitForIdle()
        row("Why is the build slow").performTouchInput { longClick() }
        compose.onNodeWithText("Select").performClick()
        shot("selection")
        compose.onNodeWithContentDescription("Cancel selection").performClick()
        compose.waitForIdle()
        shot("archive") { compose.runOnIdle { h.shell.openFromOutside(Route.SettingsPage("Archive")) } }
    }
}
