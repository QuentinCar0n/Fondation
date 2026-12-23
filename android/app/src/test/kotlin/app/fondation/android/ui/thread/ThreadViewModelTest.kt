package app.fondation.android.ui.thread

import androidx.lifecycle.SavedStateHandle
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.UiError
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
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
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.TimelineItemView
import uniffi.fondation_client_core.TimelineKind
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

private class MemStore : SecureStore {
    private val map = HashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

@OptIn(ExperimentalCoroutinesApi::class)
class ThreadViewModelTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val fake = FakeCoreClient()
    private lateinit var observer: ClientObserver
    private val repo = FondationRepository({ obs -> observer = obs; fake }, scope, MemStore())
    private val dispatcher = StandardTestDispatcher()

    @BeforeTest fun setUp() { Dispatchers.setMain(dispatcher) }
    private val opened = mutableListOf<ThreadViewModel>()
    @AfterTest fun tearDown() = endViewModels(dispatcher, scope, opened)

    private fun shell(status: String) =
        ShellView("Mac", emptyList(), listOf(ThreadView("t1", "p1", "Title", status, 0L)), 0uL)

    private fun item(kind: TimelineKind, cached: Boolean = false) =
        TimelineItemView("i1", 1uL, kind, "text", false, cached)

    private fun newVm(id: String = "t1") = ThreadViewModel(repo, SavedStateHandle(mapOf("threadId" to id))).also(opened::add)

    private fun TestScope.settle(what: String = "condition", cond: () -> Boolean) {
        val end = System.nanoTime() + 5_000_000_000L
        while (!cond()) {
            advanceUntilIdle()
            check(System.nanoTime() < end) { "not reached: $what" }
            if (!cond()) Thread.sleep(5)
        }
    }

    @Test fun opensThreadOnInit() = runTest(dispatcher) {
        newVm()
        settle("open") { fake.openedThreads.toList() == listOf("t1") }
    }

    @Test fun failedOpenIsRetriedWhenOnlineAndTheErrorCleared() = runTest(dispatcher) {
        fake.openFailure = ClientException.InvalidState("not attached")
        val vm = newVm()
        settle("first open") { fake.openedThreads.size == 1 }
        // Offline at the cold start: no error shown, the connection label says it.
        assertEquals(null, vm.state.value.error)
        repo.call { connectionState() }
        observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.CONNECTING))
        advanceUntilIdle()
        observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.ONLINE))
        settle("second open, error shown") { fake.openedThreads.size == 2 && vm.state.value.error != null }
        fake.openFailure = null
        // States are a StateFlow: let the collector see the drop before the next ONLINE.
        observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.CONNECTING))
        advanceUntilIdle()
        observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.ONLINE))
        settle("third open, error cleared") { fake.openedThreads.size == 3 && vm.state.value.error == null }
    }

    @Test fun restoresThreadIdFromSavedState() = runTest(dispatcher) {
        fake.timelines["t9"] = listOf(item(TimelineKind.Assistant))
        val vm = newVm("t9")
        // The items can come from the cache before the open reaches the core.
        settle("items and open") { vm.state.value.items.size == 1 && fake.openedThreads.isNotEmpty() }
        assertEquals(listOf("t9"), fake.openedThreads.toList())
        assertEquals(listOf("t9"), fake.timelineReads.distinct())
    }

    @Test fun cachedApprovalIsNotActionable() = runTest(dispatcher) {
        val cached = item(TimelineKind.Approval("r1", true), cached = true)
        val live = item(TimelineKind.Approval("r1", true), cached = false)
        val done = item(TimelineKind.Approval("r1", false), cached = false)
        assertTrue(!cached.isActionable())
        assertTrue(live.isActionable())
        assertTrue(!done.isActionable())
        assertTrue(!item(TimelineKind.Assistant).isActionable())
        assertTrue(item(TimelineKind.Question("q", true)).isActionable())
        assertTrue(!item(TimelineKind.Question("q", true), cached = true).isActionable())
        // The view model itself also refuses to answer a cached request.
        fake.timelines["t1"] = listOf(cached)
        val vm = newVm()
        settle("items") { vm.state.value.items.size == 1 }
        vm.approve("r1", true)
        advanceUntilIdle(); Thread.sleep(50); advanceUntilIdle()
        assertEquals(0, fake.approvalCalls.size)
    }

    @Test fun liveApprovalApprovesOnce() = runTest(dispatcher) {
        fake.timelines["t1"] = listOf(item(TimelineKind.Approval("r1", true)))
        val vm = newVm()
        settle("items") { vm.state.value.items.size == 1 }
        vm.approve("r1", true)
        vm.approve("r1", true)
        settle("call") { fake.approvalCalls.isNotEmpty() }
        advanceUntilIdle(); Thread.sleep(50); advanceUntilIdle()
        assertEquals(listOf(Triple("t1", "r1", true)), fake.approvalCalls.toList())
    }

    @Test fun retryReusesIdempotencyKey() = runTest(dispatcher) {
        val vm = newVm()
        fake.sendFailure = ClientException.Network("down")
        vm.onDraft("hello")
        vm.send()
        settle("error") { vm.state.value.error != null && !vm.state.value.sending }
        assertEquals(UiError.Network, vm.state.value.error)
        assertEquals("hello", vm.state.value.draft)
        fake.sendFailure = null
        vm.send()
        settle("sent") { fake.sendCalls.size == 2 && !vm.state.value.sending }
        val keys = fake.sendCalls.map { it.options.idempotencyKey }
        assertNotNull(keys[0])
        assertEquals(keys[0], keys[1])
        assertEquals("", vm.state.value.draft)
    }

    @Test fun editedDraftGetsNewKeyAndIsKeptWhenEditedDuringSend() = runTest(dispatcher) {
        val vm = newVm()
        val gate = CompletableDeferred<Unit>()
        fake.gate = gate
        vm.onDraft("hello")
        vm.send()
        settle("call") { fake.sendCalls.isNotEmpty() }
        vm.onDraft("hello and more")
        gate.complete(Unit)
        settle("done") { !vm.state.value.sending }
        assertEquals("hello and more", vm.state.value.draft)
        vm.send()
        settle("second") { fake.sendCalls.size == 2 && !vm.state.value.sending }
        assertTrue(fake.sendCalls[0].options.idempotencyKey != fake.sendCalls[1].options.idempotencyKey)
    }

    @Test fun busyThreadKeepsDraft() = runTest(dispatcher) {
        val vm = newVm()
        fake.sendFailure = ClientException.Server(400u, "thread is busy")
        vm.onDraft("hello")
        vm.send()
        settle("busy") { vm.state.value.error == UiError.Busy && !vm.state.value.sending }
        assertEquals("hello", vm.state.value.draft)
        assertEquals("This thread is busy. Try again when the turn ends.", BUSY_MESSAGE)
    }

    @Test fun stopCallsInterrupt() = runTest(dispatcher) {
        val vm = newVm()
        vm.stop()
        settle("interrupt") { fake.interrupts.toList() == listOf("t1") }
    }

    @Test fun answeredCardCanBeRetriedAfterFailureAndIsIgnoredWhileSending() = runTest(dispatcher) {
        fake.timelines["t1"] = listOf(item(TimelineKind.Approval("r1", true)))
        val vm = newVm()
        settle("items") { vm.state.value.items.size == 1 }
        val gate = CompletableDeferred<Unit>()
        fake.approvalGate = gate
        fake.approvalFailure = ClientException.Network("down")
        vm.approve("r1", true)
        settle("sending") { "r1" in vm.state.value.answering }
        vm.approve("r1", false) // ignored while the first answer is in flight
        gate.complete(Unit)
        settle("failed") { vm.state.value.error == UiError.Network && vm.state.value.answering.isEmpty() }
        assertEquals(1, fake.approvalCalls.size)
        // Retry after the failure, then again after a success that leaves the card pending.
        fake.approvalGate = null
        fake.approvalFailure = null
        vm.approve("r1", true)
        settle("retry") { fake.approvalCalls.size == 2 && vm.state.value.answering.isEmpty() }
        vm.approve("r1", true)
        settle("again") { fake.approvalCalls.size == 3 }
    }

    @Test fun runningFollowsShellStatus() = runTest(dispatcher) {
        fake.shellValue = shell("awaiting_input")
        val vm = newVm()
        scope.launch { repo.call { } }
        settle("running") { vm.state.value.running }
        fake.shellValue = shell("idle")
        observer.onEvent(ClientEvent.ShellChanged)
        settle("idle") { !vm.state.value.running }

        for (s in listOf("starting", "running", "awaiting_input", "compacting", "awaiting_checkpoint")) {
            assertTrue(isRunningStatus(s), s)
        }
        for (s in listOf("idle", "settled", "failed")) assertTrue(!isRunningStatus(s), s)
        assertTrue(!isRunningStatus(null))
    }
}
