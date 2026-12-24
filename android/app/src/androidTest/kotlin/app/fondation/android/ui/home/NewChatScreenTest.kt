package app.fondation.android.ui.home

import androidx.activity.ComponentActivity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onLast
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import app.fondation.android.data.SampleAccount
import app.fondation.android.data.SampleData
import app.fondation.android.data.SettingKeys
import app.fondation.android.support.ShellHost
import app.fondation.android.support.Shots
import app.fondation.android.ui.shell.Route
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.Timeout
import uniffi.fondation_client_core.EnvironmentView
import uniffi.fondation_client_core.JsonResponse
import uniffi.fondation_client_core.PairedMachine
import uniffi.fondation_client_core.RequestMethod

/** The new chat page, its sheets, the page of a computer and Arrange threads, over a fake core. */
class NewChatScreenTest {
    @get:Rule(order = 0) val limit: Timeout = Timeout(120, TimeUnit.SECONDS)
    @get:Rule(order = 1) val compose = createAndroidComposeRule<ComponentActivity>()

    private var clone: String? = null
    private val client = SampleData.client().apply {
        val shell = shellValue!!
        shellValue = shell.copy(
            activeThreads = shell.activeThreads.map { if (it.id == "t3") it.copy(pinned = true) else it },
            environment = EnvironmentView("e1", "Studio", "studio.local", "macos", "arm64", false, 1u, 1u, "1.4.0", 0uL, listOf("http://100.64.0.7:7433"), null, emptyList(), emptyList()),
        )
        paired.add(PairedMachine("e1", "http://studio")); paired.add(PairedMachine("e2", "http://192.0.2.8:7433"))
        requestImpl = { method, path, _ ->
            val body = when {
                path.endsWith("/git/status") -> """{"is_repo":true,"branch":"main","dirty_files":0,"ahead":0,"behind":0,"push_hooks":null}"""
                path.endsWith("/git/refs") -> """[{"name":"main","is_current":true,"is_remote":false},{"name":"login-fix","is_current":false,"is_remote":false,"worktree_path":"/w/login"},{"name":"origin/tokens","is_current":false,"is_remote":true}]"""
                path.endsWith("/git/switch") -> "{}"
                path.endsWith("/worktree-repositories") -> if (method == RequestMethod.PUT) "{}" else """{"repositories":["/p/api"]}"""
                path.endsWith("/repositories") -> """[{"name":"api","relative_path":"api","repository_path":"/p/api"},{"name":"web","relative_path":"apps/web","repository_path":"/p/web"}]"""
                path.endsWith("/clone") -> clone
                path.endsWith("/clone/cancel") -> { clone = """{"phase":"cancelled","message":null}"""; "{}" }
                path == "/api/connection/scopes" -> """{"scopes":["orchestration:read","orchestration:operate"]}"""
                path == "/api/server/update" -> """{"serverVersion":"1.4.0","channelConfigured":true,"serverSelfUpdate":"app","state":{"status":"idle"},"release":null,"providers":{},"updatableProviders":[]}"""
                path == "/api/server/update/check" -> """{"fromVersion":"1.4.0","targetVersion":"1.5.0","required":false}"""
                path == "/api/shell/archived" -> "[]"
                path == "/api/dispatch" -> "{}"
                else -> null
            }
            JsonResponse(if (body == null) 404u else 200u, body, null, emptyList())
        }
    }
    private val phone get() = Shots.device == "phone"

    private fun host(look: String = "dark", before: ShellHost.() -> Unit = {}) = ShellHost(client).apply {
        settings.set(SettingKeys.COLOR_SCHEME, look)
        graph.repository.ensureStarted()
        before()
        show(compose)
        compose.runOnIdle { shell.setHomeProject("p1") }
    }

    private fun waitFor(s: String) = compose.waitUntil(8_000) { compose.onAllNodes(hasText(s, substring = true)).fetchSemanticsNodes().isNotEmpty() }
    private fun waitSpoken(s: String) = compose.waitUntil(8_000) { compose.onAllNodes(hasContentDescription(s, substring = true)).fetchSemanticsNodes().isNotEmpty() }
    private fun shot(name: String, look: String) { compose.waitForIdle(); Thread.sleep(500); Shots.screen("home-$name-$look") }
    private fun openBranches(h: ShellHost) = compose.runOnIdle { h.shell.openFromOutside(Route.BranchPicker("p1")) }

    @Test fun aRecentChatOpensFromThePage() {
        assumeTrue(phone)
        val h = host()
        waitFor("Fix the flaky login test")
        compose.onAllNodesWithText("Summary of the scheduler chapter").onLast().performClick()
        compose.waitUntil(5_000) { h.shell.state.value.openThread == "t4" }
    }

    @Test fun theProjectOfTheChatIsChosenInTheHeader() {
        assumeTrue(phone)
        val h = host()
        waitSpoken("Project: Atlas web")
        compose.onNodeWithContentDescription("Project: Atlas web").performClick()
        compose.onNodeWithText("No project").performClick()
        waitSpoken("Project: No project")
        assertEquals(null, h.graph.newChat.state.value.project)
    }

    @Test fun aBranchIsCheckedOutOrStartsAWorktree() {
        val h = host()
        compose.waitUntil(8_000) { h.graph.newChat.state.value.refsJson != null }
        openBranches(h)
        waitFor("login-fix")
        compose.onNodeWithText("login-fix").performClick()
        compose.waitUntil(5_000) { h.shell.state.value.sheets.isEmpty() }
        assertTrue(client.requests.any { it == "POST /api/projects/p1/git/switch" })
        openBranches(h)
        waitFor("New worktree")
        compose.onNodeWithText("New worktree").performClick()
        waitFor("origin/tokens")
        compose.onNodeWithText("origin/tokens").performClick()
        compose.waitUntil(5_000) { h.shell.state.value.sheets.isEmpty() }
        assertEquals("From tokens (remote)", h.graph.newChat.state.value.branches().label)
    }

    @Test fun aCloneCanBeStoppedAndHoldsTheMessage() {
        clone = """{"phase":"cloning","message":null}"""
        host()
        waitFor("Cloning Atlas web")
        waitFor("Wait for the project clone to finish.")
        compose.onAllNodes(hasSetTextAction()).onFirst().performTextInput("hello")
        compose.onNodeWithTag("fd.composer.send").assertIsNotEnabled()
        compose.onNodeWithText("Cancel").performClick()
        waitFor("Cancelled cloning Atlas web")
        compose.onNodeWithText("Remove project").assertIsDisplayed()
    }

    @Test fun aThreadIsMovedWithoutAFinger() {
        val h = host()
        compose.runOnIdle { h.shell.openFromOutside(Route.ArrangeThreads) }
        waitFor("Pinned (1)")
        val actions = compose.onNodeWithContentDescription("Reorder Summary of the scheduler chapter").fetchSemanticsNode().config.getOrNull(SemanticsActions.CustomActions).orEmpty()
        assertEquals(listOf("Pin", "Settle"), actions.map { it.label })
        compose.runOnIdle { actions.first().action() }
        compose.waitUntil(5_000) { client.requests.count { it == "POST /api/dispatch" } == 2 }
    }

    @Test fun aThreadIsDraggedToPinned() {
        val h = host()
        compose.runOnIdle { h.shell.openFromOutside(Route.ArrangeThreads) }
        waitFor("Pinned (1)")
        val top = compose.onNodeWithText("Pinned (1)").fetchSemanticsNode().boundsInRoot.center.y
        compose.onNodeWithContentDescription("Reorder Summary of the scheduler chapter").performTouchInput {
            down(center)
            repeat(10) { moveBy(androidx.compose.ui.geometry.Offset(0f, -40f), 16) }
        }
        val from = compose.onNodeWithContentDescription("Reorder Summary of the scheduler chapter").fetchSemanticsNode().boundsInRoot.center.y
        compose.onNodeWithContentDescription("Reorder Summary of the scheduler chapter").performTouchInput { moveBy(androidx.compose.ui.geometry.Offset(0f, top - from + 400f), 16) }
        waitFor("Pin")
        shot("arrange-drag", "dark")
        compose.onNodeWithContentDescription("Reorder Summary of the scheduler chapter").performTouchInput { up() }
        compose.waitUntil(5_000) { client.requests.count { it == "POST /api/dispatch" } == 2 }
    }

    @Test fun picturesDark() = pictures("dark")
    @Test fun picturesLight() = pictures("light")

    private fun pictures(look: String) {
        client.signedIn = true
        client.overviewImpl = { SampleAccount.overview() }
        val h = host(look)
        compose.waitUntil(8_000) { h.graph.newChat.state.value.refsJson != null && h.graph.account.state.value.approved }
        shot("page", look)
        openBranches(h)
        waitFor("login-fix")
        compose.onNodeWithText("New worktree").performClick()
        shot("branch", look)
        compose.runOnIdle { h.shell.closeSheet() }
        shot("worktree", look)
        compose.runOnIdle { h.shell.openFromOutside(Route.Repositories("p1")) }
        waitFor("apps/web")
        shot("repositories", look)
        compose.runOnIdle { h.shell.closeSheet(); h.shell.openFromOutside(Route.ArrangeThreads) }
        waitFor("Pinned (1)")
        shot("arrange", look)
        compose.runOnIdle { h.shell.closeSheet(); h.shell.openFromOutside(Route.Environment("e1")) }
        waitFor("Version 1.4.0")
        shot("computer", look)
        compose.onNodeWithText("Check for updates").performScrollTo().performClick()
        waitFor("Version 1.5.0 is available.")
        compose.onNodeWithText("Update to 1.5.0").performScrollTo()
        shot("computer-update", look)
    }

    @Test fun cloneLight() {
        clone = """{"phase":"failed","message":"The repository does not exist, or this machine cannot read it."}"""
        host("light")
        waitFor("Failed to clone Atlas web")
        shot("clone-failed", "light")
    }
}
