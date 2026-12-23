package app.fondation.android.data

import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.TimelineItemView
import uniffi.fondation_client_core.TimelineKind

/** A machine with two projects, for tests and screenshots. */
object SampleData {
    val shell = ShellView(
        environmentName = "Studio",
        projects = listOf(ProjectView("p1", "Atlas web", "/Users/dev/src/atlas-web"), ProjectView("p2", "Kernel notes", "/Users/dev/src/kernel-notes")),
        activeThreads = listOf(
            ThreadView("t1", "p1", "Fix the flaky login test", "awaiting_input", 5),
            ThreadView("t2", "p1", "Move the settings to the new store", "running", 4),
            ThreadView("t3", "p1", "Why is the build slow on Mondays?", "idle", 3),
            ThreadView("t4", "p2", "Summary of the scheduler chapter", "idle", 2),
        ),
        settledCount = 3u,
    )

    private fun item(n: Int, kind: TimelineKind, text: String, streaming: Boolean = false) = TimelineItemView("i$n", n.toULong(), kind, text, streaming, false)

    val timeline = listOf(
        item(1, TimelineKind.User, "The login test fails one time in five. Can you find out why?"),
        item(2, TimelineKind.Tool, "Ran npm test -- login"),
        item(3, TimelineKind.Assistant, "The test does not wait for the session cookie:\n\n- `login()` returns before the cookie is written\n- the next request then goes out **without** it\n\n```ts\nawait page.waitForResponse('/session')\n```\n\nI can add this wait and run the test fifty times."),
        item(4, TimelineKind.User, "Yes, please."),
        item(5, TimelineKind.Approval("r1", true), "Run: npm test -- login --repeat 50"),
    )

    fun client() = FakeCoreClient().apply {
        state = ConnectionState.ONLINE
        attached = true
        shellValue = shell
        timelines["t1"] = timeline
        timelines["t3"] = timeline.take(3)
    }
}

class MemoryStore(vararg pairs: Pair<String, String>) : SecureStore {
    private val map = java.util.concurrent.ConcurrentHashMap(mapOf(*pairs))
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}
