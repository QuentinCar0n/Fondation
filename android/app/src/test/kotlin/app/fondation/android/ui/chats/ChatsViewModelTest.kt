package app.fondation.android.ui.chats

import app.fondation.android.data.CoreDaemonApi
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.MemoryStore
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.testSettings
import app.fondation.android.support.endViewModels
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import uniffi.fondation_client_core.ChatSections
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.JsonResponse
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.ThreadView

@OptIn(ExperimentalCoroutinesApi::class)
class ChatsViewModelTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val fake = FakeCoreClient().apply { state = ConnectionState.ONLINE }
    private val repo = FondationRepository({ fake }, scope, MemoryStore())
    private val settings = testSettings()
    private val dispatcher = StandardTestDispatcher()
    private lateinit var vm: ChatsViewModel
    private val events = CopyOnWriteArrayList<ChatsEvent>()
    /** Path to status and body. Anything else is a 404. */
    private val routes = java.util.concurrent.ConcurrentHashMap<String, Pair<Int, String>>()
    private val sent = CopyOnWriteArrayList<Pair<String, String?>>()

    private fun thread(id: String, project: String, status: String, at: Long) = ThreadView(id, project, "title $id", status, at)

    @BeforeTest fun setUp() {
        Dispatchers.setMain(dispatcher)
        fake.shellValue = ShellView(
            "Mac", listOf(ProjectView("p1", "One", "/a"), ProjectView("p2", "Two", "/b")),
            listOf(thread("a", "p1", "idle", 10), thread("b", "p2", "running", 5), thread("c", "p1", "running", 30)), 0uL,
        )
        fake.requestImpl = { method, path, body ->
            if (method == RequestMethod.POST) sent.add(path to body)
            val (status, text) = routes[path] ?: (404 to "")
            JsonResponse(status.toUShort(), text, null, emptyList())
        }
        vm = ChatsViewModel(repo, CoreDaemonApi(repo), settings, compute = Dispatchers.Unconfined)
    }

    @AfterTest fun tearDown() = endViewModels(dispatcher, scope, listOf(vm))

    private fun TestScope.settle(cond: () -> Boolean) {
        val end = System.nanoTime() + 5_000_000_000L
        while (!cond()) {
            // Not "until idle": the minute of the list never ends.
            testScheduler.advanceTimeBy(20)
            testScheduler.runCurrent()
            check(System.nanoTime() < end) { "condition not reached, state=${vm.state.value}, events=$events, sent=$sent" }
            if (!cond()) Thread.sleep(2)
        }
    }

    private fun TestScope.load() {
        backgroundScope.launch { vm.state.collect {} }
        backgroundScope.launch { vm.events.collect { events.add(it) } }
        scope.launch { repo.call { } }
        settle { vm.state.value.list != null }
    }

    private fun projects() = assertIs<ChatSections.Organized>(vm.state.value.list!!.sections).projects

    @Test fun projectsComeByActivityWithTheirChats() = runTest(dispatcher) {
        load()
        assertEquals(listOf("One", "Two"), projects().map { it.name })
        assertEquals(listOf("c", "a"), projects()[0].rows.map { it.id })
    }

    @Test fun aFilterAndASettingChangeTheSections() = runTest(dispatcher) {
        load()
        vm.filterProject("p2")
        settle { vm.state.value.list!!.sections is ChatSections.Project }
        vm.filterProject(null)
        settings.set(SettingKeys.GROUP_BY_PROJECT, false)
        settle { vm.state.value.list!!.sections is ChatSections.Flat }
    }

    @Test fun aSearchWaitsForThePauseAndReadsMessages() = runTest(dispatcher) {
        routes["/api/search"] = 200 to """[{"thread_id":"b","thread_title":"x","ordinal":1,"snippet":"s","score_millis":1}]"""
        load()
        vm.search("ki")
        vm.search("kiwi")
        settle { vm.state.value.searchPhase == SearchPhase.Done }
        assertEquals(1, fake.requests.count { it.contains("/api/search") })
        assertEquals(listOf("b"), assertIs<ChatSections.Results>(vm.state.value.list!!.sections).rows.map { it.id })
        vm.search("")
        settle { vm.state.value.searchPhase == SearchPhase.Idle }
        assertEquals(listOf("kiwi"), vm.history())
        routes.remove("/api/search")
        vm.search("other")
        settle { vm.state.value.searchPhase == SearchPhase.Failed }
    }

    @Test fun settleCanBeUndoneForEightSeconds() = runTest(dispatcher) {
        routes["/api/dispatch"] = 200 to "{}"
        load()
        vm.settle(listOf("a"))
        settle { vm.state.value.undo != null }
        assertEquals(UndoKind.Settled, vm.state.value.undo!!.kind)
        // The machine wants an envelope: a bare command is a 422.
        val body = kotlinx.serialization.json.Json.parseToJsonElement(sent.single().second!!) as kotlinx.serialization.json.JsonObject
        assertEquals(setOf("idempotency_key", "command"), body.keys)
        assertEquals("""{"type":"settle_thread","thread_id":"a","settled":true}""", body["command"].toString())
        settle { events.any { it == ChatsEvent.CloseThread(listOf("a")) } }
        vm.undo()
        settle { sent.size == 2 }
        assertTrue(sent[1].second!!.contains("\"settled\":false"))
        assertNull(vm.state.value.undo)
        vm.unpin(listOf("a"))
        settle { vm.state.value.undo != null }
        testScheduler.advanceTimeBy(ChatsViewModel.UNDO_MS + 1)
        settle { vm.state.value.undo == null }
    }

    @Test fun aRefusalNamesTheActionAndTriesAgain() = runTest(dispatcher) {
        routes["/api/dispatch"] = 409 to "The thread is busy."
        load()
        vm.settle(listOf("a", "b"))
        settle { events.isNotEmpty() }
        val failure = assertIs<ChatsEvent.Failure>(events.single())
        assertEquals("Could not settle 2 threads" to "The thread is busy.", failure.title to failure.message)
        assertNull(vm.state.value.undo)
        routes["/api/dispatch"] = 200 to "{}"
        failure.retry!!()
        settle { vm.state.value.undo?.threads?.keys == setOf("a", "b") }
    }

    @Test fun anArchiveKeepsWhatTheMachineRefused() = runTest(dispatcher) {
        routes["/api/threads/archive"] = 200 to """{"done":["a"],"failures":[{"thread_id":"b","message":"It works."}]}"""
        load()
        vm.archive(listOf("a", "b"))
        settle { events.any { it is ChatsEvent.Failure } }
        assertEquals(setOf("a"), vm.state.value.undo!!.threads.keys)
        assertEquals("Could not archive thread", events.filterIsInstance<ChatsEvent.Failure>().single().title)
        vm.undo()
        settle { sent.count { it.first == "/api/threads/archive" } == 2 }
        assertTrue(sent.last().second!!.contains("\"archived\":false"))
    }

    @Test fun selectionTakesEveryThreadThenNone() = runTest(dispatcher) {
        load()
        vm.select(emptySet())
        settle { vm.state.value.selection != null }
        vm.toggleAll()
        settle { vm.state.value.selection?.size == 3 }
        vm.toggle("a")
        settle { vm.state.value.plan.count == 2u }
        vm.toggleAll()
        vm.toggleAll()
        settle { vm.state.value.selection?.isEmpty() == true }
    }

    @Test fun aNewGroupJoinsTheOneWithTheSameName() = runTest(dispatcher) {
        routes["/api/dispatch"] = 200 to "{}"
        fake.shellValue = fake.shellValue!!.let { s -> s.copy(activeThreads = s.activeThreads + thread("g", "p1", "idle", 1).copy(groupName = "Release")) }
        load()
        vm.newGroup("a", " release ")
        settle { sent.isNotEmpty() }
        assertTrue(sent.single().second!!.contains("\"group_name\":\"Release\""))
        vm.newGroup("a", "subagents")
        vm.newGroup("a", "  ")
        testScheduler.advanceTimeBy(100)
        assertEquals(1, sent.size)
    }

    @Test fun foldsAndVisitsAreKept() = runTest(dispatcher) {
        load()
        vm.toggleFold(ChatKeys.FOLDED, "p1")
        settle { vm.state.value.folded == setOf("p1") }
        vm.toggleFold(ChatKeys.FOLDED, "p1")
        settle { vm.state.value.folded.isEmpty() }
        vm.visited("a")
        vm.markUnread(listOf("b"))
        settle { fake.visits.size == 2 }
        assertContentEquals(listOf("seen:a", "unread:b"), fake.visits.sorted())
    }
}
