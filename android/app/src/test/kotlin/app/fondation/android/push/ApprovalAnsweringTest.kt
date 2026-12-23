package app.fondation.android.push

import app.fondation.android.data.AnswerQueue
import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.MemoryStore
import app.fondation.android.data.string
import app.fondation.android.data.testSettings
import app.fondation.android.ui.thread.feed.FakeDaemon
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import uniffi.fondation_client_core.AnswerResult
import uniffi.fondation_client_core.ApprovalScope
import uniffi.fondation_client_core.NotificationAnswer

class ApprovalAnsweringTest {
    private fun result(title: String, waiting: Boolean) = AnswerResult("tag", "t1", title, "", null, null, false, waiting, null)

    @Test fun anAnswerThatWaitsIsTriedAgainAndTheJobEndsWithIt() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val waiting = ArrayDeque<NotificationAnswer>()
        val fake = FakeCoreClient()
        fake.answerQueue = object : AnswerQueue {
            override val isEmpty get() = waiting.isEmpty()
            override val nextAttemptAtMs get() = if (waiting.isEmpty()) null else System.currentTimeMillis() + 100
            override suspend fun answer(machine: String, answer: NotificationAnswer): AnswerResult { waiting += answer; return result("queued", true) }
            override suspend fun flush(machine: String, allDue: Boolean): List<AnswerResult> { waiting.clear(); return listOf(result("sent", false)) }
        }
        val shown = java.util.concurrent.CopyOnWriteArrayList<String>()
        val awake = java.util.concurrent.CopyOnWriteArrayList<Boolean>()
        val state = testSettings().state
        val answering = ApprovalAnswering(FondationRepository({ fake }, scope, MemoryStore()), { state }, scope, { shown += it.title }, { awake += it })
        answering.answer(NotificationAnswer("t1", "r1", ApprovalScope.ONCE, false, "tag", null, "git push", "Studio")).join()
        assertEquals(listOf("queued"), shown.toList())
        assertEquals(true, awake.last())
        val end = System.nanoTime() + 5_000_000_000L
        while (shown.size < 2) { check(System.nanoTime() < end); Thread.sleep(20) }
        Thread.sleep(50)
        assertEquals(listOf("queued", "sent"), shown.toList())
        assertEquals(false, awake.last())
        scope.cancel()
    }

    @Test fun aNoticeIsTiedToTheRequestItNames() = runTest {
        assertEquals("req_1", requestOf("approval:req_1"))
        assertEquals("bot_7", requestOf("card:bot_7"))
        assertNull(requestOf("awaiting_input:run_1"))
        assertNull(requestOf(null))
        val api = FakeDaemon()
        assertNull(openApproval(api, "t1", null))
        api.answer("/api/threads/t1", """{"items":[{"kind":{"type":"approval_request","request_id":"a","command":"one"}},{"kind":{"type":"approval_request","request_id":"b","command":"two"}},{"kind":{"type":"approval_request","request_id":"c","decision":"approve_once"}}]}""")
        assertEquals("two", openApproval(api, "t1", null)?.string("command"))
        assertEquals("one", openApproval(api, "t1", "a")?.string("command"))
        // Answered already: never the one beside it.
        assertNull(openApproval(api, "t1", "c"))
    }
}
