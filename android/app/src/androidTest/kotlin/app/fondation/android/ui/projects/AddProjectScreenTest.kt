package app.fondation.android.ui.projects

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import app.fondation.android.data.SampleData
import app.fondation.android.data.SettingKeys
import app.fondation.android.support.ShellHost
import app.fondation.android.support.Shots
import app.fondation.android.ui.shell.Route
import org.junit.Rule
import org.junit.Test
import uniffi.fondation_client_core.JsonResponse

class AddProjectScreenTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private fun host(look: String = "dark", scopes: String? = null) = ShellHost(
        SampleData.client().apply {
            requestImpl = { _, path, _ ->
                val body = when (path) {
                    "/api/sources/github-repos" -> "[]"
                    "/api/sources/browse" -> """{"path":"/Users/dev","parent":"/Users","home":"/Users/dev","exists":true,"entries":[{"name":"Documents","path":"/Users/dev/Documents"},{"name":"src","path":"/Users/dev/src"}]}"""
                    "/api/sources/new-project" -> """{"project_id":"p2"}"""
                    "/api/connection/scopes" -> scopes
                    else -> null
                }
                JsonResponse(if (body == null) 404u else 200u, body, null, emptyList())
            }
        },
    ).apply { settings.set(SettingKeys.COLOR_SCHEME, look); show(compose); compose.runOnIdle { shell.openFromOutside(Route.AddProject) } }

    private fun waitFor(s: String) = compose.waitUntil(5_000) { compose.onAllNodes(hasText(s, substring = true)).fetchSemanticsNodes().isNotEmpty() }

    @Test fun aNewProjectOpensItsDraft() {
        val h = host()
        waitFor("GitHub repository")
        compose.onNodeWithText("New project").performClick()
        waitFor("Goes in")
        compose.onNode(hasSetTextAction()).performTextInput("kiwi")
        waitFor("Creates /Users/dev/kiwi on Studio")
        compose.onNodeWithText("Create project").performClick()
        compose.waitUntil(5_000) { h.shell.state.value.chats.lastOrNull() == Route.Draft("p2") }
    }

    @Test fun aConnectionWithoutTheRightSaysSo() {
        host(scopes = """{"scopes":["orchestration:read"]}""")
        waitFor("This connection cannot add projects.")
        compose.onNodeWithText("Local folder").assertIsNotEnabled()
    }

    @Test fun picturesDark() = pictures("dark")
    @Test fun picturesLight() = pictures("light")

    private fun pictures(look: String) {
        val h = host(look)
        fun shot(name: String, wait: String) { waitFor(wait); compose.waitForIdle(); Thread.sleep(500); Shots.screen("projects-$name-$look") }
        fun open(r: Route) = compose.runOnIdle { h.shell.openFromOutside(r) }
        shot("source", "GitHub repository")
        open(Route.NewProject); shot("new", "Goes in")
        open(Route.LocalFolder()); shot("folder", "Documents")
        open(Route.CloneRepository(github = true)); shot("github", "Lookup repository")
        open(Route.CloneDestination("https://github.com/org/repo.git", "org/repo", "repo")); shot("destination", "Clones into")
        compose.onNodeWithText("Clone project").assertIsDisplayed()
    }
}
