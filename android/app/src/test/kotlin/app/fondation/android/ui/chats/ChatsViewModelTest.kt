package app.fondation.android.ui.chats

import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.ThreadView
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals

private class MemStore : SecureStore {
    private val map = HashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

@OptIn(ExperimentalCoroutinesApi::class)
class ChatsViewModelTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val fake = FakeCoreClient()
    private val repo = FondationRepository({ fake }, scope, MemStore())
    private val dispatcher = StandardTestDispatcher()
    private lateinit var vm: ChatsViewModel

    private fun thread(id: String, project: String?, status: String, at: Long) =
        ThreadView(id, project, "title $id", status, at)

    @BeforeTest fun setUp() {
        Dispatchers.setMain(dispatcher)
        fake.shellValue = ShellView(
            "Mac",
            listOf(ProjectView("p1", "One", "/a"), ProjectView("p2", "Two", "/b")),
            listOf(thread("a", "p1", "idle", 10), thread("b", "p2", "running", 5), thread("c", "p1", "running", 30)),
            0uL,
        )
        vm = ChatsViewModel(repo)
    }

    @AfterTest fun tearDown() { Dispatchers.resetMain(); scope.cancel() }

    private fun TestScope.settle(cond: () -> Boolean) {
        val end = System.nanoTime() + 5_000_000_000L
        while (!cond()) {
            advanceUntilIdle()
            check(System.nanoTime() < end) { "condition not reached, state=${vm.state.value}" }
            if (!cond()) Thread.sleep(5)
        }
    }

    private fun TestScope.load() {
        scope.launch { repo.call { } }
        settle { vm.state.value.groups.isNotEmpty() }
    }

    @Test fun groupsByProjectSortedByUpdate() = runTest(dispatcher) {
        load()
        val groups = vm.state.value.groups
        assertEquals(listOf("p1", "p2"), groups.map { it.project.id })
        assertEquals(listOf("c", "a"), groups[0].threads.map { it.id })
        assertEquals(listOf("b"), groups[1].threads.map { it.id })
    }

    @Test fun statusMapsToBadge() {
        for (s in listOf("running", "starting", "compacting")) assertEquals(ThreadBadge.RUNNING, badgeFor(s))
        for (s in listOf("awaiting_input", "awaiting_checkpoint")) assertEquals(ThreadBadge.WAITING, badgeFor(s))
        for (s in listOf("idle", "completed", "")) assertEquals(ThreadBadge.NONE, badgeFor(s))
    }

    @Test fun refreshCallsRefreshShell() = runTest(dispatcher) {
        load()
        vm.refresh()
        settle { fake.refreshes.get() == 1 && !vm.state.value.refreshing }
        assertEquals(1, fake.refreshes.get())
    }
}
