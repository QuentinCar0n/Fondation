package app.fondation.android.ui.thread

import androidx.lifecycle.SavedStateHandle
import app.fondation.android.data.MessageQueue
import app.fondation.android.support.testDraft
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import app.fondation.android.R
import app.fondation.android.data.SampleThreads
import app.fondation.android.data.UiError
import app.fondation.android.data.testSettings
import app.fondation.android.ui.thread.feed.ReplyItem
import app.fondation.android.ui.thread.feed.RowItem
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
import uniffi.fondation_client_core.JsonResponse
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.TimelineCard
import uniffi.fondation_client_core.TimelineItemView
import uniffi.fondation_client_core.TimelineKind
import uniffi.fondation_client_core.TimelineRowContent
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

    private fun newVm(id: String = "t1") = testSettings().let { settings ->
        ThreadViewModel(repo, SavedStateHandle(mapOf("threadId" to id)), settings, draft = testDraft(scope, settings, id), queue = MessageQueue(repo, { settings.state }, scope)).also(opened::add)
    }
    private val ThreadViewModel.busy get() = composer.state.value.sending
    private val ThreadViewModel.written get() = draft.text.value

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
        settle("more opens, error shown") { fake.openedThreads.size >= 2 && vm.state.value.error != null }
        val opens = fake.openedThreads.size
        fake.openFailure = null
        // States are a StateFlow: let the collector see the drop before the next ONLINE.
        observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.CONNECTING))
        advanceUntilIdle()
        observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.ONLINE))
        settle("one more open, error cleared") { fake.openedThreads.size > opens && vm.state.value.error == null }
    }

    @Test fun restoresThreadIdFromSavedState() = runTest(dispatcher) {
        fake.timelines["t9"] = listOf(item(TimelineKind.Assistant))
        val vm = newVm("t9")
        // The items can come from the cache before the open reaches the core.
        settle("items and open") { vm.feed.state.value.items.any { it is RowItem || it is ReplyItem } && fake.openedThreads.isNotEmpty() }
        assertEquals(listOf("t9"), fake.openedThreads.toList())
    }

    @Test fun cachedApprovalIsNotActionable() = runTest(dispatcher) {
        val cached = item(TimelineKind.Approval("r1", true), cached = true)
        // Nothing shown from the offline copy can be answered.
        fake.timelines["t1"] = listOf(cached)
        val vm = newVm()
        settle("items") { vm.feed.state.value.items.any { it is RowItem || it is ReplyItem } }
        vm.approve("r1", true)
        advanceUntilIdle(); Thread.sleep(50); advanceUntilIdle()
        assertEquals(0, fake.approvalCalls.size)
    }

    @Test fun liveApprovalApprovesOnce() = runTest(dispatcher) {
        fake.timelines["t1"] = listOf(item(TimelineKind.Approval("r1", true)))
        val vm = newVm()
        settle("items") { vm.feed.state.value.items.any { it is RowItem || it is ReplyItem } }
        vm.approve("r1", true)
        vm.approve("r1", true)
        settle("call") { fake.approvalCalls.isNotEmpty() }
        advanceUntilIdle(); Thread.sleep(50); advanceUntilIdle()
        assertEquals(listOf(Triple("t1", "r1", true)), fake.approvalCalls.toList())
    }

    private val box get() = fake.box
    private fun online() { fake.state = ConnectionState.ONLINE }
    private suspend fun attached() { online(); repo.call { connectionState() } }

    @Test fun aSentMessageLeavesTheFieldAtOnceAndKeepsWhatIsTypedMeanwhile() = runTest(dispatcher) {
        attached()
        val vm = newVm()
        val gate = CompletableDeferred<Unit>()
        box.gate = gate
        vm.draft.set("hello")
        settle("online") { vm.connection.value == ConnectionState.ONLINE }
        vm.send()
        settle("on its way") { box.sent.size == 1 && vm.written.isEmpty() }
        vm.draft.set("and more")
        gate.complete(Unit)
        settle("done") { !vm.busy }
        assertEquals("and more", vm.written)
        assertEquals("supervised", box.sent.single().runtimeMode)
        assertEquals(null, box.sent.single().followUp)
    }

    @Test fun aRefusedMessageComesBackWithItsReason() = runTest(dispatcher) {
        attached()
        val vm = newVm()
        settle("online") { vm.connection.value == ConnectionState.ONLINE }
        box.status = 409
        box.reason = "The thread is busy"
        vm.draft.set("hello")
        vm.send()
        settle("refused") { vm.commands.alert.value != null && !vm.busy }
        assertEquals("hello", vm.written)
        assertEquals(ThreadAlert(UiText.of(R.string.message_not_sent), UiText.Raw("The thread is busy")), vm.commands.alert.value)
        assertTrue(box.list.isEmpty())
    }

    @Test fun aMessageWrittenOfflineWaitsInTheOutbox() = runTest(dispatcher) {
        val vm = newVm()
        vm.draft.set("hello")
        vm.send()
        settle("queued") { box.list.size == 1 && vm.written.isEmpty() && !vm.busy }
        assertTrue(box.sent.isEmpty())
        // "Edit" takes it back, before what was typed since.
        vm.draft.set("later")
        vm.composer.edit(box.list.single())
        settle("back") { vm.written == "hello\nlater" && box.list.isEmpty() }
    }

    @Test fun aLostMessageFailsWithItsFilesAndGoesAgain() = runTest(dispatcher) {
        attached()
        val vm = newVm()
        settle("online") { vm.connection.value == ConnectionState.ONLINE }
        vm.draft.files.restore(listOf(uniffi.fondation_client_core.TurnAttachment("h", "a.png", "image/png", 3uL)))
        box.status = 0
        vm.send()
        settle("failed") { box.list.singleOrNull()?.state == uniffi.fondation_client_core.MessageSendState.FAILED }
        assertTrue(vm.draft.files.state.value.files.isEmpty())
        box.status = 200
        vm.composer.retry(box.list.single())
        settle("sent") { box.sent.size == 2 && box.list.isEmpty() }
    }

    @Test fun stopCallsInterrupt() = runTest(dispatcher) {
        val vm = newVm()
        vm.stop()
        settle("interrupt") { fake.interrupts.toList() == listOf("t1") }
    }

    @Test fun answeredCardCanBeRetriedAfterFailureAndIsIgnoredWhileSending() = runTest(dispatcher) {
        fake.timelines["t1"] = listOf(item(TimelineKind.Approval("r1", true)))
        val vm = newVm()
        settle("items") { vm.feed.state.value.items.any { it is RowItem || it is ReplyItem } }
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

    // The commands of the thread, and what the machine answers.

    private fun answers(impl: (path: String, body: String?) -> Pair<Int, String>) {
        fake.requestImpl = { _, path, body -> impl(path, body).let { (status, text) -> JsonResponse(status.toUShort(), text, null, emptyList()) } }
    }

    @Test fun aThreadThatFailsToLoadSaysWhyAndIsAskedAgain() = runTest(dispatcher) {
        fake.state = ConnectionState.ONLINE
        fake.openFailure = ClientException.Server(500u, "database is locked")
        val vm = newVm("unknown")
        repo.call { connectionState() }
        settle("failure") { vm.state.value.loadFailure != null }
        assertTrue(fake.openedThreads.size >= 3)
        fake.openFailure = null
        vm.retryLoad()
        settle("cleared") { vm.state.value.loadFailure == null && vm.state.value.error == null }
    }

    @Test fun aThreadTheMachineDoesNotKnowIsSaid() = runTest(dispatcher) {
        fake.openFailure = ClientException.Server(404u, "no such thread")
        val vm = newVm("gone")
        var event: ThreadEvent? = null
        backgroundScope.launch { vm.commands.events.collect { event = it } }
        settle("not found") { event == ThreadEvent.NotFound }
    }

    @Test fun aQuoteGoesAtTheTopOfTheNextMessage() = runTest(dispatcher) {
        SampleThreads.talk.let { fake.threadCalls.threads["t1"] = it; fake.shellValue = ShellView("Mac", emptyList(), listOf(it.view), 0uL) }
        val vm = newVm()
        settle("items") { vm.feed.state.value.ready }
        vm.quote("first-reply", "the next request then goes out without it")
        settle("quote") { vm.state.value.quote != null }
        vm.draft.set("Why?")
        vm.send()
        settle("sent") { fake.box.sent.isNotEmpty() || fake.box.list.isNotEmpty() }
        val text = (fake.box.sent + fake.box.list.map { it.turn }).first().text
        settle("cleared") { vm.state.value.quote == null }
        assertTrue(text.startsWith("[Assistant quote](fondation-citation://v1/") && text.endsWith(")\n\nWhy?"), text)
        assertEquals(null, vm.state.value.quote)
        assertEquals("", vm.written)
    }

    @Test fun aQuoteNobodyWroteIsRefusedAloud() = runTest(dispatcher) {
        fake.threadCalls.threads["t1"] = SampleThreads.talk
        val vm = newVm()
        settle("items") { vm.feed.state.value.ready }
        vm.quote("first-reply", "words nobody wrote")
        settle("alert") { vm.commands.alert.value?.title == UiText.of(R.string.quote_not_located) }
    }

    @Test fun editFromHereKeepsTheDraftAndBringsTheMessageBack() = runTest(dispatcher) {
        fake.threadCalls.threads["t1"] = SampleThreads.talk
        val asked = java.util.concurrent.CopyOnWriteArrayList<String>()
        answers { path, body -> if (path.endsWith("edit-from-here")) { asked += body.orEmpty(); 200 to """{"removed_items":2,"text":"x"}""" } else 404 to "" }
        val vm = newVm()
        settle("items") { vm.feed.state.value.ready }
        val row = vm.feed.state.value.items.filterIsInstance<RowItem>().first { it.key == "t1-7" }
        val entry = (row.row.content as TimelineRowContent.Item).entry
        vm.draft.set("half a thought")
        vm.editFromHere(entry.ordinal, (entry.card as TimelineCard.User).message, revertFiles = true)
        settle("asked") { asked.isNotEmpty() && vm.written != "half a thought" }
        assertTrue("\"revert_files\":true" in asked.single(), asked.single())
        assertEquals("Yes, please. Then write what you did in the changelog, with the numbers.\nhalf a thought", vm.written)
    }

    @Test fun aRefusalOfTheMachineIsShownWithItsWords() = runTest(dispatcher) {
        answers { path, _ -> if (path == "/api/dispatch") 409 to "The thread is busy" else 404 to "" }
        val vm = newVm()
        vm.commands.rename("  New name ")
        settle("alert") { vm.commands.alert.value != null }
        assertEquals(UiText.Raw("The thread is busy"), vm.commands.alert.value?.message)
        vm.commands.dismissAlert()
        vm.commands.delete()
        settle("again") { vm.commands.alert.value?.retry != null }
    }

    @Test fun theModePickedGoesWithTheNextMessage() = runTest(dispatcher) {
        val vm = newVm()
        assertEquals("supervised", vm.state.value.runtimeMode)
        vm.setRuntimeMode("full_access")
        vm.draft.set("go")
        settle("mode") { vm.state.value.runtimeMode == "full_access" }
        vm.send()
        settle("queued") { box.list.isNotEmpty() }
        assertEquals("full_access", box.list.single().turn.runtimeMode)
        vm.setRuntimeMode("root")
        settle("unknown") { vm.state.value.runtimeMode == "supervised" }
    }

    @Test fun stopIsFollowedUntilTheAgentLeaves() = runTest(dispatcher) {
        var alive = true
        answers { path, _ -> if (path == "/api/shell/agent-alive") 200 to """{"alive":$alive}""" else 404 to "" }
        val vm = newVm()
        vm.stop()
        assertTrue(vm.stopWatch.state.value.pending)
        val end = System.nanoTime() + 3_000_000_000L
        while (!vm.stopWatch.state.value.alive && System.nanoTime() < end) { testScheduler.advanceTimeBy(100); Thread.sleep(2) }
        alive = false
        settle("gone") { !vm.stopWatch.state.value.pending }
    }
}
