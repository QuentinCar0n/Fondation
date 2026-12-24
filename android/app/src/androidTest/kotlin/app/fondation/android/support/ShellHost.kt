package app.fondation.android.support

import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.remember
import androidx.compose.ui.test.junit4.AndroidComposeTestRule
import androidx.lifecycle.SavedStateHandle
import androidx.test.ext.junit.rules.ActivityScenarioRule
import androidx.test.platform.app.InstrumentationRegistry
import app.fondation.android.AppGraph
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.MemoryStore
import app.fondation.android.data.SampleData
import app.fondation.android.data.SettingsStore
import app.fondation.android.ui.allAreas
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.AreaRegistry
import app.fondation.android.ui.shell.AppRoot
import app.fondation.android.ui.shell.Gate
import app.fondation.android.ui.shell.ShellViewModel
import app.fondation.android.ui.theme.FondationTheme
import java.util.UUID
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import uniffi.fondation_client_core.ClientObserver

typealias Rule = AndroidComposeTestRule<ActivityScenarioRule<ComponentActivity>, ComponentActivity>

/**
 * The real shell over a fake core, with settings of its own. An area adds its test rows or
 * screens with [extra].
 */
class ShellHost(
    val client: FakeCoreClient = SampleData.client(),
    paired: Boolean = true,
    private val extra: List<Area> = emptyList(),
) {
    /** The core's side of the app: send it an event to play the machine. */
    lateinit var observer: ClientObserver
        private set
    val graph = AppGraph(
        InstrumentationRegistry.getInstrumentation().targetContext, "test-${UUID.randomUUID()}",
        if (paired) MemoryStore("current_endpoint" to "http://studio") else MemoryStore(), { observer = it; client },
    )
    val settings: SettingsStore = runBlocking { graph.settings.await() }
    val viewModel by lazy { ShellViewModel(graph.repository, settings, graph.share, SavedStateHandle()) }
    val shell get() = viewModel.shell

    init {
        runBlocking {
            graph.repository.call { }
            withTimeout(5_000) { graph.gate.state.first { it != Gate.Loading } }
        }
    }

    fun show(rule: Rule, dark: Boolean? = null) {
        rule.runOnUiThread { rule.activity.enableEdgeToEdge(SystemBarStyle.dark(0), SystemBarStyle.dark(0)) }
        // As the activity of the app does.
        @Suppress("DEPRECATION")
        rule.runOnUiThread { rule.activity.window.setSoftInputMode(android.view.WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE) }
        rule.setContent {
            FondationTheme(settings, dark) {
                val areas = remember { AreaRegistry(allAreas + extra) }
                AppRoot(viewModel, graph, settings, areas, null, onRequestDone = {})
            }
        }
        rule.waitForIdle()
    }
}
