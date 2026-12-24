package app.fondation.android.ui.thread.feed

import androidx.compose.runtime.Immutable
import app.fondation.android.data.FondationRepository
import java.time.LocalDate
import java.time.ZoneId
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.MarkdownOptions
import uniffi.fondation_client_core.QuoteSource
import uniffi.fondation_client_core.ScrollRow
import uniffi.fondation_client_core.ThreadPageView
import uniffi.fondation_client_core.TimelineCard
import uniffi.fondation_client_core.TimelineFeed
import uniffi.fondation_client_core.TimelineFolds
import uniffi.fondation_client_core.TimelineModel
import uniffi.fondation_client_core.TimelineOptions
import uniffi.fondation_client_core.TimelineRow
import uniffi.fondation_client_core.TimelineRowContent
import uniffi.fondation_client_core.TimelineStatus
import uniffi.fondation_client_core.TimelineUpdate
import uniffi.fondation_client_core.TimelineWorkingRow
import uniffi.fondation_client_core.WorktreeSetup

/** What the rows of a thread depend on beside its items. */
data class FeedSettings(val timeline: TimelineOptions, val markdown: MarkdownOptions)

@Immutable
data class FeedState(
    val items: List<FeedItem> = emptyList(),
    /** A page is there, from the machine or from the offline copy. */
    val ready: Boolean = false,
    /** False: older rows, already here, join the list in a moment. */
    val complete: Boolean = true,
    /** From the offline copy: shown, not to act on. */
    val cached: Boolean = false,
    val page: ThreadPageView? = null,
    val working: TimelineWorkingRow? = null,
    val status: TimelineStatus? = null,
    /** Row of the last message of the user, for "Open threads at your last message". */
    val lastUserRow: String? = null,
    /** The oldest item here, for a saved place that is older. */
    val firstOrdinal: ULong? = null,
    val worktree: WorktreeSetup? = null,
)

/**
 * A thread as a list ready to draw. The core groups and words the items; the Markdown is read here,
 * off the main thread, before a state is published. Streaming text comes 25 times a second at most.
 */
class ThreadFeed(
    private val repo: FondationRepository,
    val threadId: String,
    settings: Flow<FeedSettings>,
    private val scope: CoroutineScope,
    context: CoroutineContext = Dispatchers.Default.limitedParallelism(1),
    private val docs: ReplyDocs = ReplyDocs(),
    private val zone: () -> ZoneId = ZoneId::systemDefault,
    private val today: (ZoneId) -> LocalDate = LocalDate::now,
) {
    private val folds = TimelineFolds()
    private val model = lazy { TimelineModel(DEFAULTS, folds) }
    private val trigger = Channel<Unit>(Channel.CONFLATED)

    // Touched by the feed coroutine only.
    private val cells = ArrayList<Cell>()
    private var frame = FeedFrame()
    /** The rows before this one are not read yet: a long thread shows its end first. */
    private var shownFrom = 0

    @Volatile private var wanted: FeedSettings? = null
    @Volatile private var setup: Pair<Boolean, String?> = false to null
    @Volatile private var children: String? = null
    @Volatile private var setupScript: String? = null
    @Volatile private var marks: Map<ULong, String> = emptyMap()
    @Volatile private var handoffPending = false
    @Volatile private var toFormat: Pair<String, String>? = null

    private val _state = MutableStateFlow(FeedState())
    val state: StateFlow<FeedState> = _state.asStateFlow()

    init {
        scope.launch(context) {
            for (u in trigger) {
                step()
                // The older rows join a few hundred at a time, news of the machine in between.
                while (shownFrom > 0 && trigger.isEmpty) readOlder()
                if (shownFrom > 0) trigger.trySend(Unit) else delay(MIN_INTERVAL_MS)
            }
        }
        scope.launch { repo.changes(threadId).collect { trigger.trySend(Unit) } }
        scope.launch { repo.connection.collect { trigger.trySend(Unit) } }
        scope.launch { settings.collect { wanted = it; trigger.trySend(Unit) } }
    }

    fun setWorkOpen(runId: String, firstItemId: String, running: Boolean, open: Boolean) = fold { setWorkOpen(runId, firstItemId, running, open) }
    fun setPlanOpen(planId: String, open: Boolean) = fold { setPlanOpen(planId, open) }
    fun setMessageOpen(itemId: String, open: Boolean) = fold { setMessageOpen(itemId, open) }
    private fun fold(change: TimelineFolds.() -> Unit) { folds.change(); trigger.trySend(Unit) }

    /** The answer of `GET /api/threads/<id>/worktree-setup`, null when there is none. */
    fun setWorktreeSetup(json: String?, script: String?) { setupScript = script; setup = true to json; trigger.trySend(Unit) }
    /** The threads of the sub-agents, a JSON array of `ThreadSummary`: their cards follow them. */
    fun setChildThreads(json: String) { children = json; trigger.trySend(Unit) }
    /** Lines an area draws after an item, by its ordinal (see `timelineMark`). */
    fun setMarks(byOrdinal: Map<ULong, String>) { marks = byOrdinal; trigger.trySend(Unit) }
    /** The next message goes to another account: the divider stands at the end. */
    fun setHandoffPending(pending: Boolean) { handoffPending = pending; trigger.trySend(Unit) }
    /** "Show full message" of a reply shown as plain text. */
    fun formatLarge(itemId: String, text: String) { toFormat = itemId to text; trigger.trySend(Unit) }

    // Questions to the model. Each one takes its lock: call them off the main thread.
    fun itemJson(itemId: String): String? = model.value.itemJson(itemId)
    fun quoteSource(quote: String, itemId: String?): QuoteSource? = model.value.quoteSource(quote, itemId)
    fun lastMessageOrdinal(): ULong = model.value.lastMessageOrdinal()
    fun newMessages(after: ULong): Int = model.value.newMessages(after).toInt()
    fun status(readOnly: Boolean, awayFromEnd: Boolean): TimelineStatus = model.value.status(readOnly, awayFromEnd)
    fun scrollRows(): List<ScrollRow> = model.value.scrollRows()
    fun retryAfterSetup() = model.value.retryAfterSetup()

    private suspend fun step() {
        val m = model.value
        val (feed, page) = repo.call { feedTimeline(threadId, m) to threadPage(threadId) }.getOrNull() ?: return
        // Closed while on screen (32 other threads were used since): what is shown stays until it opens again.
        if (!feed.open && cells.isEmpty() && !_state.value.ready) return
        m.setConnected(repo.connection.value == ConnectionState.ONLINE)
        var readAgain = false
        wanted?.let { m.setOptions(it.timeline); readAgain = docs.setOptions(it.markdown) }
        setup.let { (known, json) -> if (known) m.setWorktreeSetup(json) }
        children?.let { runCatching { m.setChildThreads(it) }; children = null }
        toFormat?.let { (id, text) -> docs.format(id, text); toFormat = null; readAgain = true }
        publish(m, m.update(), feed, page, readAgain)
    }

    private fun publish(m: TimelineModel, u: TimelineUpdate, feed: TimelineFeed, page: ThreadPageView?, readAgain: Boolean) {
        val zone = zone()
        val from = u.from.toInt()
        val removed = u.removed.toInt()
        moveWindow(u.rows, from, removed)
        val fresh = u.rows.mapIndexed { i, row -> if (from + i < shownFrom) Cell(row, null, emptyList()) else cellOf(row, zone, ::replyDoc) }
        // The usual case while a reply is written: the same rows, one of them with more text.
        val replaced = fresh.size == removed && fresh.indices.all { fresh[it].sameShape(cells[from + it]) }
        val gone = if (replaced) emptyList() else cells.subList(from, from + removed).map { it.row.firstItemId() }
        cells.subList(from, from + removed).clear()
        cells.addAll(from, fresh)
        if (readAgain) for (i in shownFrom until cells.size) cells[i] = cellOf(cells[i].row, zone, ::replyDoc)
        if (gone.isNotEmpty()) docs.keepOnly(cells.mapTo(HashSet()) { it.row.firstItemId() })
        val thread = page?.thread
        val next = FeedFrame(
            hasEarlier = u.hasEarlier && shownFrom == 0, working = u.working != null, compacting = u.compacting,
            settled = thread?.settledAtMs != null, snoozed = thread?.snoozedUntilMs != null, handoffPending = handoffPending, marks = marks,
        )
        val before = _state.value
        val items = when {
            before.ready && replaced && !readAgain && next == frame -> replace(before.items, fresh)
            else -> assemble(cells.subList(shownFrom, cells.size), next, today(zone))
        }
        frame = next
        _state.value = FeedState(
            items = items, ready = true, complete = shownFrom == 0, cached = feed.cached, page = page, working = u.working,
            status = m.status(readOnly = wanted?.timeline?.canOperate == false, awayFromEnd = true),
            lastUserRow = cells.asReversed().firstOrNull { it.row.isUser() }?.row?.id,
            firstOrdinal = u.firstOrdinal, worktree = m.worktreeSetup(setupScript),
        )
    }

    /** Which rows show at first: the last ones, from the last message of the user at least. Later changes keep what shows. */
    private fun moveWindow(rows: List<TimelineRow>, from: Int, removed: Int) {
        val size = cells.size - removed + rows.size
        shownFrom = when {
            cells.isEmpty() -> minOf(size - FIRST_ROWS, rows.indexOfLast { it.isUser() }.let { if (it < 0) size else it }).coerceAtLeast(0)
            shownFrom == 0 || from >= shownFrom -> shownFrom
            from + removed <= shownFrom -> shownFrom + rows.size - removed
            else -> (size - (cells.size - shownFrom)).coerceAtLeast(0)
        }
    }

    private fun readOlder() {
        val zone = zone()
        val start = (shownFrom - OLDER_ROWS).coerceAtLeast(0)
        for (i in start until shownFrom) cells[i] = cellOf(cells[i].row, zone, ::replyDoc)
        shownFrom = start
        val before = _state.value
        if (start == 0) frame = frame.copy(hasEarlier = before.page?.hasEarlier == true)
        _state.value = before.copy(items = assemble(cells.subList(start, cells.size), frame, today(zone)), complete = start == 0)
    }

    private fun TimelineRow.isUser() = (content as? TimelineRowContent.Item)?.entry?.card is TimelineCard.User

    private fun replyDoc(row: TimelineRow, text: String): ReplyDoc {
        val entry = (row.content as TimelineRowContent.Item).entry
        return docs.doc(entry.itemId, text, (entry.card as TimelineCard.Assistant).reply.streaming)
    }

    private companion object {
        const val MIN_INTERVAL_MS = 40L
        const val FIRST_ROWS = 40
        const val OLDER_ROWS = 150
        val DEFAULTS = defaultTimelineOptions()
    }
}

/** The list keeps its places: same row, same day, same hole, as many items with the same keys. */
private fun Cell.sameShape(other: Cell): Boolean =
    row.id == other.row.id && day == other.day && row.gap == other.row.gap && row.lastOrdinal == other.row.lastOrdinal &&
        items.size == other.items.size

/** Puts the items of the changed rows in their place, found from the end: that is where a thread moves. */
private fun replace(items: List<FeedItem>, fresh: List<Cell>): List<FeedItem> {
    if (fresh.isEmpty()) return items
    val byKey = HashMap<String, FeedItem>()
    fresh.forEach { cell -> cell.items.forEach { byKey[it.key] = it } }
    val out = ArrayList(items)
    var i = out.lastIndex
    while (i >= 0 && byKey.isNotEmpty()) {
        byKey.remove(out[i].key)?.let { out[i] = it }
        i--
    }
    return out
}
