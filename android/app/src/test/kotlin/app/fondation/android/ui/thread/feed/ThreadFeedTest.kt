package app.fondation.android.ui.thread.feed

import app.fondation.android.data.FakeThread
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.MemoryStore
import app.fondation.android.data.SampleThreads
import app.fondation.android.data.ThreadWriter
import app.fondation.android.data.testSettings
import java.time.LocalDate
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotSame
import kotlin.test.assertSame
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.put
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.ClientObserver
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.MarkdownOptions
import uniffi.fondation_client_core.MarkdownUpdate

/** The list of a thread, from the machine to what the screen draws. The core is the real one. */
class ThreadFeedTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private lateinit var observer: ClientObserver
    private val settings = testSettings()

    @AfterTest fun end() = scope.cancel()

    private class CountingReader : MarkdownReader by CoreMarkdown {
        var streamed = 0
        var whole = 0
        override fun document(text: String, options: MarkdownOptions) = CoreMarkdown.document(text, options).also { whole++ }
        override fun stream(options: MarkdownOptions): (String) -> MarkdownUpdate = CoreMarkdown.stream(options).let { read -> { t -> streamed++; read(t) } }
    }

    private fun feed(thread: FakeThread, reader: MarkdownReader = CoreMarkdown, online: Boolean = true, change: (FeedSettings) -> FeedSettings = { it }): ThreadFeed {
        val client = SampleThreads.client(thread).apply { if (!online) state = ConnectionState.OFFLINE }
        val repo = FondationRepository({ observer = it; client }, scope, MemoryStore("current_endpoint" to "http://studio"))
        return ThreadFeed(repo, thread.view.id, MutableStateFlow(change(settings.feedSettings(ThreadCatalog()))), scope, docs = ReplyDocs(reader))
    }

    private fun ThreadFeed.wait(what: String, cond: (FeedState) -> Boolean): FeedState = runBlocking {
        try { withTimeout(10_000) { state.first(cond) } } catch (e: kotlinx.coroutines.TimeoutCancellationException) { throw AssertionError("not reached: $what, has ${state.value.items.map { it.key }}", e) }
    }
    private fun changed(id: String) = observer.onEvent(ClientEvent.TimelineDelta(id))

    @Test fun aThreadIsAListWithItsDaysAndItsFolds() {
        val state = feed(SampleThreads.talk).wait("page") { it.ready }
        val keys = state.items.map { it.key }
        assertEquals("header", keys.first())
        assertEquals("slot:end", keys.last())
        assertEquals(2, keys.count { it.startsWith("day-") }, "$keys")
        assertTrue(keys.indexOf("first-reply") < keys.indexOfLast { it.startsWith("day-") })
        val last = state.items.filterIsInstance<ReplyItem>().last()
        assertTrue(last.reply.showsActions, "the latest reply has its bar")
        assertTrue(state.items.filterIsInstance<ReplyItem>().dropLast(1).none { it.reply.showsActions })
        assertEquals("t1-7", state.lastUserRow)
    }

    @Test fun aLongReplyIsCutInPieces() {
        val items = feed(SampleThreads.markdown).wait("page") { it.ready }.items.filterIsInstance<ReplyItem>()
        assertTrue(items.size > 1)
        assertEquals("long", items[0].key)
        assertEquals("long#1", items[1].key)
        assertEquals(items[0].doc.blocks.size, items.sumOf { it.to - it.from })
        assertTrue(items.last().last && items.dropLast(1).none { it.last })
    }

    @Test fun textOfAReplyBeingWrittenChangesItsLastPieceOnly() {
        val start = (1..9).joinToString("\n\n") { "Paragraph $it." }
        val thread = SampleThreads.running({ it.command("npm test"); it.reply(start, id = "live", streaming = true) })
        val reader = CountingReader()
        val feed = feed(thread, reader)
        val before = feed.wait("page") { it.ready && it.items.any { i -> i.key == "live#1" } }
        val whole = reader.whole
        thread.append("live", start.length.toLong(), " And more words")
        changed("run")
        val after = feed.wait("text") { s -> s.items.filterIsInstance<ReplyItem>().any { it.reply.text.endsWith("more words") } }
        assertEquals(before.items.map { it.key }, after.items.map { it.key })
        val replaced = before.items.zip(after.items).filter { (a, b) -> a !== b }.map { it.first.key }
        assertEquals(listOf("live", "live#1"), replaced, "only the reply being written")
        // The first piece is another object, with the same blocks: nothing in it is drawn again.
        val (a, b) = before.items.first { it.key == "live" } as ReplyItem to after.items.first { it.key == "live" } as ReplyItem
        for (i in a.from until a.to) assertSame(a.doc.blocks[i], b.doc.blocks[i])
        assertNotSame(a.doc.blocks.last(), b.doc.blocks.last())
        assertEquals(whole, reader.whole, "the replies that did not change are not read again")
    }

    @Test fun earlierItemsJoinAtTheTop() {
        val thread = SampleThreads.long(turns = 5, earlier = 4)
        val feed = feed(thread)
        val before = feed.wait("page") { it.ready }
        assertTrue(before.items.any { it.key == "load-earlier" } && before.items.none { it.key == "a0" })
        assertEquals(13uL, before.firstOrdinal)
        thread.loadEarlier()
        changed("long")
        val after = feed.wait("earlier") { s -> s.items.any { it.key == "a0" } }
        assertTrue(after.items.none { it.key == "load-earlier" })
        assertEquals(before.items.last { it is ReplyItem }.key, after.items.last { it is ReplyItem }.key)
    }

    @Test fun theOfflineCopyShowsThenTheMachineConfirmsIt() {
        val thread = SampleThreads.talk.also { it.cached = true }
        val feed = feed(thread)
        assertTrue(feed.wait("copy") { it.ready }.cached)
        thread.confirm()
        changed("t1")
        assertTrue(feed.wait("live") { !it.cached }.items.any { it.key == "last-reply" })
    }

    @Test fun aTurnThatRunsHasItsRowAndLosesItsTimerOffline() {
        val thread = SampleThreads.running({ it.command("npm test", exit = null) })
        val live = feed(thread).wait("page") { it.working?.label == "Running a command" }
        assertTrue(live.items.any { it.key == "b2-thinking" })
        assertEquals(thread.view.runStartedAtMs, live.working?.startedAtMs)
        assertEquals("npm test", live.working?.detail)
        // Nothing proves it still runs.
        val gone = feed(SampleThreads.running({ it.command("npm test", exit = null) }), online = false).wait("offline") { it.working?.label == "Last seen working" }
        assertEquals(null, gone.working?.startedAtMs)
    }

    @Test fun marksAndTheHandoffStandInTheirPlace() {
        val feed = feed(SampleThreads.talk)
        val state = feed.wait("page") { it.ready }
        val row = state.items.filterIsInstance<ReplyItem>().first { it.key == "first-reply" }.row
        feed.setMarks(mapOf(row.lastOrdinal to "thread-moved"))
        feed.setHandoffPending(true)
        val keys = feed.wait("mark") { s -> s.items.any { it is MarkItem } && s.items.any { it.key == "handoff-pending" } }.items.map { it.key }
        assertEquals(keys.indexOf("first-reply") + 1, keys.indexOf("mark-thread-moved"))
        assertTrue(keys.indexOf("handoff-pending") > keys.indexOf("last-reply"))
    }

    @Test fun aQuoteFindsItsMessage() {
        val feed = feed(SampleThreads.talk)
        feed.wait("page") { it.ready }
        assertEquals("first-reply", feed.quoteSource("the next request then goes out without it", null)?.itemId)
        assertEquals(null, feed.quoteSource("words nobody wrote", null))
        val from = feed.lastMessageOrdinal()
        assertEquals(0, feed.newMessages(from))
    }

    @Test fun anIdSeenTwiceIsDrawnOnce() {
        val feed = feed(SampleThreads.talk)
        val rows = feed.wait("page") { it.ready }.items.filterIsInstance<ReplyItem>().map { it.row }
        val cell = cellOf(rows[0], java.time.ZoneId.systemDefault()) { _, _ -> ReplyDoc(rowsOf(1)) }
        val list = assemble(listOf(cell, cell), FeedFrame(), LocalDate.now())
        assertEquals(1, list.count { it is ReplyItem })
    }

    private fun rowsOf(n: Int) = CoreMarkdown.document((1..n).joinToString("\n\n") { "p$it" }, MarkdownOptions(false, emptyList(), emptyList(), false)).blocks

    @Test fun aVeryLongThreadShowsItsEndFirst() {
        val thread = SampleThreads.long(400)
        val feed = feed(thread)
        val first = feed.wait("end") { it.ready }
        assertTrue(first.items.any { it.key == "a399" })
        assertTrue(!first.complete && first.items.none { it.key == "a0" || it.key == "empty-thread" })
        thread.put(app.fondation.android.data.FakeItem("late", 9_000, "x", ThreadWriter.noon(0), "assistant_message") { put("text", "Late") })
        changed("long")
        val all = feed.wait("all") { s -> s.complete && s.items.any { it.key == "late" } }
        assertEquals((0 until 400).map { "a$it" } + "late", all.items.filterIsInstance<ReplyItem>().map { it.key })
        assertEquals(400, all.items.count { it is RowItem && it.key.startsWith("q") })
    }

    @Test fun anEmptyThreadSaysSo() {
        val feed = feed(FakeThread(SampleThreads.talk.view, emptyList()))
        assertTrue(feed.wait("page") { it.ready }.items.any { it.key == "empty-thread" })
        assertEquals("EEEMMMd", app.fondation.android.ui.thread.status.daySkeleton(LocalDate.of(2026, 1, 2), LocalDate.of(2026, 12, 23)))
        assertEquals("yMMMd", app.fondation.android.ui.thread.status.daySkeleton(LocalDate.of(2025, 1, 2), LocalDate.of(2026, 12, 23)))
        assertTrue(ThreadWriter.noon(1) < ThreadWriter.noon(0))
    }
}
