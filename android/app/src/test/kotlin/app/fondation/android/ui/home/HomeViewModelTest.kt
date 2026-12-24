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
import app.fondation.android.support.testDraft
import app.fondation.android.ui.composer.MessageDraft
import app.fondation.android.ui.composer.ModelPlan
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.ClientObserver
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.JsonResponse
import uniffi.fondation_client_core.NewThreadResult
import uniffi.fondation_client_core.OutgoingTurn
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.SendTarget
import uniffi.fondation_client_core.TurnOptions
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.ShellView
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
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
    private val drafts = HashMap<String?, MessageDraft>()
    private val sent = CopyOnWriteArrayList<OutgoingTurn>()
    private val text get() = vm.draft.value.text.value

    private fun plan(p: ProjectView?) = ModelPlan("m", null, emptyList(), SendTarget(p?.defaultProviderInstanceId?.ifEmpty { null } ?: "claude-default", "m"), TurnOptions("high", null, null, null, null))
    private fun TestScope.write(t: String) { advanceUntilIdle(); vm.draft.value.set(t) }
    private val settings = testSettings()
    private lateinit var observer: ClientObserver

    @BeforeTest fun setUp() {
        Dispatchers.setMain(dispatcher)
        val api = CoreDaemonApi(repo)
        place = NewChatPlace(repo, api)
        val deliver: (OutgoingTurn) -> Unit = { sent.add(it) }
        tasks = TaskQueue(repo, CompletableDeferred(settings), scope, { deliver(it) }, retryMs = 50)
        val writing = ChatWriting({ id -> drafts.getOrPut(id) { testDraft(scope, null, "new:$id") } }, { project, _ -> plan(project) }, deliver)
        vm = HomeViewModel(repo, api, place, tasks, writing)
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

    @Test fun aMessageMakesItsChatThenLeaves() = runTest(dispatcher) {
        ready()
        val ids = collectIds()
        vm.onProject("p2")
        write(" Fix it\nplease")
        settle { vm.state.value.selectedProjectId == "p2" }
        vm.send()
        settle { ids.isNotEmpty() }
        val made = fake.newThreads.single()
        assertEquals(listOf("p2", "Fix it", "auto"), listOf(made.projectId, made.title, made.runtimeMode))
        assertEquals(false to null, made.useWorktree to made.baseBranch)
        val turn = sent.single()
        assertEquals(made.threadId to "Fix it\nplease", turn.threadId to turn.text)
        assertEquals("high", turn.options.effort)
        assertEquals(listOf(made.threadId), ids)
        assertEquals("", text)
        assertTrue(!vm.state.value.sending)
    }

    @Test fun aRetryNeverMakesASecondChat() = runTest(dispatcher) {
        ready()
        val ids = collectIds()
        fake.newThreadImpl = { NewThreadResult(it.threadId!!, it.idempotencyKey!!, 0u, "No answer") }
        write("hello")
        vm.send()
        settle { vm.state.value.error != null && !vm.state.value.sending }
        assertEquals(UiError.Network, vm.state.value.error)
        assertEquals("hello", text, "nothing is lost")
        fake.newThreadImpl = null
        vm.send()
        settle { ids.isNotEmpty() }
        assertEquals(1, fake.newThreads.map { it.threadId to it.idempotencyKey }.distinct().size)
        // Another text is another chat.
        write("hello again")
        vm.send()
        settle { sent.size == 2 }
        assertEquals(2, fake.newThreads.map { it.threadId }.distinct().size)
    }

    @Test fun anEmptyDraftDoesNotSend() = runTest(dispatcher) {
        ready()
        write("   ")
        vm.send()
        advanceUntilIdle()
        assertTrue(fake.newThreads.isEmpty() && !vm.state.value.sending)
    }

    @Test fun whatIsWrittenGoesToTheProjectChosenLast() = runTest(dispatcher) {
        ready()
        write("hello")
        vm.onProject("p2")
        settle { vm.state.value.selectedProjectId == "p2" }
        advanceUntilIdle()
        assertEquals("hello", text)
        assertEquals("", drafts.getValue("p1").text.value)
        // A fresh draft does not take the text away from its project.
        vm.freshDraft("p1")
        advanceUntilIdle()
        assertEquals("p2", vm.state.value.selectedProjectId)
    }

    @Test fun aTextWrittenDuringTheSendStays() = runTest(dispatcher) {
        ready()
        collectIds()
        val gate = CompletableDeferred<Unit>()
        fake.newThreadImpl = { gate.await(); NewThreadResult(it.threadId!!, it.idempotencyKey!!, 200u, null) }
        write("hello")
        vm.send()
        settle { fake.newThreads.isNotEmpty() }
        write("hello and more")
        gate.complete(Unit)
        settle { !vm.state.value.sending }
        assertEquals("hello and more", text)
    }

    @Test fun theChatOpensAlsoWhenNobodyListens() = runTest(dispatcher) {
        ready()
        write("hello")
        vm.send()
        settle { sent.isNotEmpty() }
        val id = kotlinx.coroutines.runBlocking(Dispatchers.Default) { kotlinx.coroutines.withTimeout(5_000) { vm.openThread.first() } }
        assertEquals(sent.single().threadId, id)
    }

    private fun answers(vararg routes: Pair<String, String>) {
        val map = routes.toMap()
        fake.requestImpl = { _, path, _ -> map[path].let { JsonResponse(if (it == null) 404u else 200u, it, null, emptyList()) } }
    }

    @Test fun aChatWithoutAProjectAsksTheMachineForItsFolder() = runTest(dispatcher) {
        ready()
        val ids = collectIds()
        vm.onProject(null)
        write("hello")
        vm.send()
        settle { vm.state.value.startFailure != null }
        assertEquals("hello", text, "nothing is lost")
        vm.startFailureSeen()
        answers("/api/shell/no-project" to """{"project_id":"prj_no_project"}""")
        vm.send()
        settle { ids.isNotEmpty() }
        assertEquals("prj_no_project", fake.newThreads.single().projectId)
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
        write("hello")
        vm.send()
        settle { ids.isNotEmpty() }
        val made = fake.newThreads.single()
        assertEquals(true to "origin/fix", made.useWorktree to made.baseBranch)
    }

    @Test fun nothingIsSentWhileTheProjectIsCloned() = runTest(dispatcher) {
        ready()
        answers("/api/projects/p1/clone" to """{"phase":"failed","message":"No access"}""")
        place.act(CloneAct.Retry)
        assertEquals(CloneAct.Retry to "An error occurred.", place.state.value.cloneFailure)
        answers("/api/projects/p1/clone" to """{"phase":"cloning","message":null}""", "/api/projects/p1/clone/retry" to "{}")
        place.act(CloneAct.Retry)
        assertEquals("Cloning One", place.state.value.clone?.title)
        write("hello")
        vm.send()
        advanceUntilIdle()
        assertTrue(fake.newThreads.isEmpty() && !vm.state.value.sending)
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
        write("hello\nagain")
        vm.send()
        settle { tasks.unsent.value.isNotEmpty() && !vm.state.value.sending }
        assertEquals("hello", tasks.unsent.value.single().title)
        assertEquals("", text)
        assertTrue(fake.newThreads.isEmpty() && fake.newThreads.isEmpty())
        // The machine is busy, then takes it: the same ids are used again.
        fake.newThreadImpl = { NewThreadResult(it.threadId!!, it.idempotencyKey!!, 503u, "busy") }
        go(ConnectionState.ONLINE)
        settle { fake.newThreads.size >= 2 }
        fake.newThreadImpl = null
        settle { sent.isNotEmpty() && tasks.unsent.value.isEmpty() }
        assertEquals(1, fake.newThreads.map { it.threadId to it.idempotencyKey }.distinct().size)
        assertEquals("hello\nagain", sent.single().text)
    }

    @Test fun aChatThatWaitsCanBeTakenBack() = runTest(dispatcher) {
        ready()
        repo.ensureStarted()
        settle { repo.chosen.value != null }
        go(ConnectionState.OFFLINE)
        write("hello")
        vm.send()
        settle { tasks.unsent.value.isNotEmpty() }
        assertEquals("hello", tasks.takeBack(tasks.unsent.value.single().task!!))
        assertTrue(tasks.unsent.value.isEmpty())
    }
}
