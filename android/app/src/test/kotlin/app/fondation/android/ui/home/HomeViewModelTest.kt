package app.fondation.android.ui.home

import app.fondation.android.data.CoreDaemonApi
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.TaskQueue
import app.fondation.android.data.UiError
import app.fondation.android.data.testSettings
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import app.fondation.android.support.endViewModels
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.ClientObserver
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.JsonResponse
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.ShellView
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

private class MemStore : SecureStore {
    private val map = HashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

@OptIn(ExperimentalCoroutinesApi::class)
class HomeViewModelTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val fake = FakeCoreClient().apply {
        state = ConnectionState.ONLINE
        shellValue = ShellView("Mac", listOf(ProjectView("p1", "One", "/a"), ProjectView("p2", "Two", "/b")), emptyList(), 0uL)
    }
    private val repo = FondationRepository({ observer = it; fake }, scope, MemStore().apply { set("current_endpoint", "http://mac") })
    private val dispatcher = StandardTestDispatcher()
    private lateinit var vm: HomeViewModel
    private lateinit var place: NewChatPlace
    private lateinit var tasks: TaskQueue
    private val settings = testSettings()
    private lateinit var observer: ClientObserver

    @BeforeTest fun setUp() {
        Dispatchers.setMain(dispatcher)
        val api = CoreDaemonApi(repo)
        place = NewChatPlace(repo, api)
        tasks = TaskQueue(repo, CompletableDeferred(settings), scope, retryMs = 50)
        vm = HomeViewModel(repo, api, place, tasks)
    }

    @AfterTest fun tearDown() = endViewModels(dispatcher, scope, listOf(vm))

    private fun TestScope.settle(cond: () -> Boolean) {
        val end = System.nanoTime() + 5_000_000_000L
        while (!cond()) {
            advanceUntilIdle()
            check(System.nanoTime() < end) { "condition not reached, state=${vm.state.value}" }
            if (!cond()) Thread.sleep(5)
        }
    }

    private fun TestScope.ready() {
        // The shell is read lazily on the first client use.
        scope.launch { repo.call { } }
        settle { vm.state.value.projects.size == 2 }
        vm.onProject("p1")
        settle { place.state.value.project?.id == "p1" }
    }

    private fun TestScope.collectIds(): MutableList<String> {
        val ids = mutableListOf<String>()
        backgroundScope.launch { vm.openThread.collect { ids.add(it) } }
        advanceUntilIdle()
        return ids
    }

    @Test fun sendCreatesThreadAndEmitsId() = runTest(dispatcher) {
        ready()
        val ids = collectIds()
        vm.onProject("p2")
        vm.onDraft("hello")
        vm.send()
        settle { ids.isNotEmpty() }
        assertEquals(listOf("t"), ids)
        val call = fake.createCalls.single()
        assertEquals("p2", call.projectId)
        assertEquals("claude-default", call.provider)
        assertEquals("hello", call.text)
        assertEquals(null, call.threadId)
        assertNotNull(call.options.idempotencyKey)
        assertEquals("", vm.state.value.draft)
        assertTrue(!vm.state.value.sending)
    }

    @Test fun partialCreateOpensThread() = runTest(dispatcher) {
        ready()
        val ids = collectIds()
        fake.createFailure = ClientException.PartialCreate("tp", "rp", "kp", "send failed")
        vm.onDraft("hello")
        vm.send()
        settle { ids.isNotEmpty() }
        assertEquals(listOf("tp"), ids)
        assertEquals("", vm.state.value.draft)
        assertEquals(null, vm.state.value.error)
    }

    @Test fun retryAfterNetworkErrorReusesIdempotencyKey() = runTest(dispatcher) {
        ready()
        val ids = collectIds()
        fake.createFailure = ClientException.Network("down")
        vm.onDraft("hello")
        vm.send()
        settle { vm.state.value.error != null && !vm.state.value.sending }
        assertEquals(UiError.Network, vm.state.value.error)
        assertEquals("hello", vm.state.value.draft)
        fake.createFailure = null
        vm.send()
        settle { ids.isNotEmpty() }
        val keys = fake.createCalls.map { it.options.idempotencyKey }
        assertEquals(2, keys.size)
        assertNotNull(keys[0])
        assertEquals(keys[0], keys[1])
    }

    @Test fun editingDraftRenewsIdempotencyKey() = runTest(dispatcher) {
        ready()
        collectIds()
        fake.createFailure = ClientException.Network("down")
        vm.onDraft("hello")
        vm.send()
        settle { vm.state.value.error != null && !vm.state.value.sending }
        vm.onDraft("hello again")
        vm.send()
        settle { fake.createCalls.size == 2 && !vm.state.value.sending }
        val keys = fake.createCalls.map { it.options.idempotencyKey }
        assertNotEquals(keys[0], keys[1])
    }

    @Test fun emptyDraftDoesNotSend() = runTest(dispatcher) {
        ready()
        vm.onDraft("   ")
        vm.send()
        advanceUntilIdle()
        Thread.sleep(50)
        advanceUntilIdle()
        assertEquals(0, fake.createCalls.size)
        assertTrue(!vm.state.value.sending)
    }

    @Test fun changingProjectRenewsIdempotencyKey() = runTest(dispatcher) {
        ready()
        collectIds()
        fake.createFailure = ClientException.Network("down")
        vm.onDraft("hello")
        vm.send()
        settle { vm.state.value.error != null && !vm.state.value.sending }
        vm.onProject("p2")
        vm.send()
        settle { fake.createCalls.size == 2 && !vm.state.value.sending }
        val keys = fake.createCalls.map { it.options.idempotencyKey }
        assertNotEquals(keys[0], keys[1])
        assertEquals("p2", fake.createCalls[1].projectId)
    }

    @Test fun openThreadIsNotLostWithoutCollector() = runTest(dispatcher) {
        ready()
        vm.onDraft("hello")
        vm.send()
        settle { fake.createCalls.isNotEmpty() }
        // Let the send finish with nobody collecting openThread.
        Thread.sleep(200)
        advanceUntilIdle()
        val id = kotlinx.coroutines.runBlocking(Dispatchers.Default) {
            kotlinx.coroutines.withTimeout(5_000) { vm.openThread.first() }
        }
        assertEquals("t", id)
    }

    @Test fun draftEditedDuringSendIsKept() = runTest(dispatcher) {
        ready()
        collectIds()
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        fake.gate = gate
        vm.onDraft("hello")
        vm.send()
        settle { fake.createCalls.isNotEmpty() }
        vm.onDraft("hello and more")
        gate.complete(Unit)
        settle { !vm.state.value.sending }
        assertEquals("hello and more", vm.state.value.draft)
    }

    private fun answers(vararg routes: Pair<String, String>) {
        val map = routes.toMap()
        fake.requestImpl = { _, path, _ -> map[path].let { JsonResponse(if (it == null) 404u else 200u, it, null, emptyList()) } }
    }

    @Test fun aChatWithoutAProjectAsksTheMachineForItsFolder() = runTest(dispatcher) {
        ready()
        val ids = collectIds()
        vm.onProject(null)
        vm.onDraft("hello")
        vm.send()
        settle { vm.state.value.startFailure != null }
        assertEquals("hello", vm.state.value.draft, "nothing is lost")
        vm.startFailureSeen()
        answers("/api/shell/no-project" to """{"project_id":"prj_no_project"}""")
        vm.send()
        settle { ids.isNotEmpty() }
        assertEquals("prj_no_project", fake.createCalls.single().projectId)
    }

    @Test fun aWorktreeStartsFromTheBranchPicked() = runTest(dispatcher) {
        ready()
        val ids = collectIds()
        answers(
            "/api/projects/p1/git/status" to """{"is_repo":true,"branch":"main","dirty_files":0,"ahead":0,"behind":0,"push_hooks":null}""",
            "/api/projects/p1/git/refs" to """[{"name":"main","is_current":true,"is_remote":false},{"name":"origin/fix","is_current":false,"is_remote":true}]""",
        )
        place.readGit("p1")
        place.setWorktree(true)
        assertTrue(place.pick("origin/fix"))
        assertEquals("From fix (remote)", place.state.value.branches().label)
        vm.onDraft("hello")
        fake.sendFailure = ClientException.Network("down")
        vm.send()
        settle { vm.state.value.error != null && !vm.state.value.sending }
        fake.sendFailure = null
        vm.send()
        settle { ids.isNotEmpty() }
        val made = fake.newThreads.single()
        assertEquals(true to "origin/fix", made.useWorktree to made.baseBranch)
        assertEquals(listOf("tw", "tw"), fake.sendCalls.map { it.threadId }, "one thread, its message sent again")
    }

    @Test fun nothingIsSentWhileTheProjectIsCloned() = runTest(dispatcher) {
        ready()
        answers("/api/projects/p1/clone" to """{"phase":"failed","message":"No access"}""")
        place.act(CloneAct.Retry)
        assertEquals(CloneAct.Retry to "An error occurred.", place.state.value.cloneFailure)
        answers("/api/projects/p1/clone" to """{"phase":"cloning","message":null}""", "/api/projects/p1/clone/retry" to "{}")
        place.act(CloneAct.Retry)
        assertEquals("Cloning One", place.state.value.clone?.title)
        vm.onDraft("hello")
        vm.send()
        advanceUntilIdle()
        assertTrue(fake.createCalls.isEmpty() && !vm.state.value.sending)
    }

    @Test fun aBranchThatDoesNotSwitchSaysWhy() = runTest(dispatcher) {
        ready()
        fake.requestImpl = { _, _, _ -> JsonResponse(409u, """{"error":"Local changes"}""", null, emptyList()) }
        assertTrue(!place.pick("fix"))
        assertEquals("Local changes", place.state.value.failure)
        assertEquals(null, place.state.value.draft.branch)
    }

    private fun go(state: ConnectionState) { fake.state = state; observer.onEvent(ClientEvent.ConnectionStateChanged(state)) }

    @Test fun aChatWrittenWhileTheMachineIsAwayLeavesWhenItAnswers() = runTest(dispatcher) {
        ready()
        repo.ensureStarted()
        tasks.start()
        settle { repo.chosen.value != null }
        go(ConnectionState.OFFLINE)
        vm.onDraft("hello\nagain")
        vm.send()
        settle { tasks.unsent.value.isNotEmpty() && !vm.state.value.sending }
        assertEquals("hello", tasks.unsent.value.single().title)
        assertEquals("", vm.state.value.draft)
        assertTrue(fake.newThreads.isEmpty() && fake.createCalls.isEmpty())
        // Its create is answered, its message is lost: the same ids are used again.
        fake.sendFailure = ClientException.Network("down")
        go(ConnectionState.ONLINE)
        settle { fake.sendCalls.size == 1 }
        fake.sendFailure = null
        settle { fake.sendCalls.size == 2 && tasks.unsent.value.isEmpty() }
        assertEquals(1, fake.newThreads.map { it.threadId to it.idempotencyKey }.distinct().size)
        assertEquals(1, fake.sendCalls.map { it.options.idempotencyKey }.distinct().size)
        assertEquals("hello\nagain", fake.sendCalls.last().text)
    }

    @Test fun aChatThatWaitsCanBeTakenBack() = runTest(dispatcher) {
        ready()
        repo.ensureStarted()
        settle { repo.chosen.value != null }
        go(ConnectionState.OFFLINE)
        vm.onDraft("hello")
        vm.send()
        settle { tasks.unsent.value.isNotEmpty() }
        assertEquals("hello", tasks.takeBack(tasks.unsent.value.single().task!!))
        assertTrue(tasks.unsent.value.isEmpty())
    }
}
