package app.fondation.android.ui.thread.feed

import androidx.compose.runtime.Immutable
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import uniffi.fondation_client_core.TimelineCard
import uniffi.fondation_client_core.TimelineReply
import uniffi.fondation_client_core.TimelineRow
import uniffi.fondation_client_core.TimelineRowContent

/** One entry of the list of a thread. The [key]s are those of the iPhone: saved places use them. */
@Immutable
sealed interface FeedItem {
    val key: String
    /** Items of one type reuse their layout in the list. */
    val type: Any
}

/** The rows that stand around the messages, in their order. */
enum class FixedRow(val key: String, val top: Boolean = false) {
    Header("header", top = true), LoadEarlier("load-earlier", top = true), Empty("empty-thread", top = true),
    Working("b2-thinking"), Compacting("compacting"), GuestShare("guest-share"), Settled("settled"),
    Background("background"), HandoffPending("handoff-pending"), Lifecycle("lifecycle"), End("slot:end"),
}

@Immutable
data class FixedItem(val row: FixedRow) : FeedItem {
    override val key get() = row.key
    override val type get() = row
}

/** The day of what follows. */
@Immutable
data class DayItem(val day: LocalDate) : FeedItem {
    override val key = "day-${day.year * 10_000 + day.monthValue * 100 + day.dayOfMonth}"
    override val type get() = "day"
}

/** "Load skipped activity": the items before [firstItemId] are not loaded. */
@Immutable
data class GapItem(val rowId: String, val firstItemId: String) : FeedItem {
    override val key = "gap-$rowId"
    override val type get() = "gap"
}

/** A line an area draws after an item ("thread moved"), see `timelineMark`. */
@Immutable
data class MarkItem(val id: String) : FeedItem {
    override val key = "mark-$id"
    override val type get() = key
}

/** A row the registry draws: a message, a card, a fold, a group of agents. */
@Immutable
class RowItem(val row: TimelineRow) : FeedItem {
    override val key: String get() = row.id
    override val type: Any = when (val c = row.content) {
        is TimelineRowContent.Item -> c.entry.card::class
        is TimelineRowContent.Work -> "work"
        is TimelineRowContent.Agents -> "agents"
    }
}

/**
 * A piece of a reply: [GROUP] blocks, so that a long reply is laid out as the reader reaches it and
 * a reply being written redraws its last piece only.
 */
@Immutable
class ReplyItem(
    val row: TimelineRow, val reply: TimelineReply, val doc: ReplyDoc, val from: Int, val to: Int, val part: Int,
) : FeedItem {
    override val key: String = if (part == 0) row.id else "${row.id}#$part"
    override val type get() = "reply"
    val first: Boolean get() = part == 0
    val last: Boolean get() = to >= doc.blocks.size

    companion object { const val GROUP = 8 }
}

/** What a list needs around its rows. */
data class FeedFrame(
    val hasEarlier: Boolean = false,
    val working: Boolean = false,
    val compacting: Boolean = false,
    val settled: Boolean = false,
    val snoozed: Boolean = false,
    val handoffPending: Boolean = false,
    /** Marks of the areas, by the ordinal of the item they follow. */
    val marks: Map<ULong, String> = emptyMap(),
)

/** A row with its day and its items, kept as long as the row does not change. */
class Cell(val row: TimelineRow, val day: LocalDate?, val items: List<FeedItem>)

/** The first item of a row: the one a hole of the page is named by. */
fun TimelineRow.firstItemId(): String = when (val c = content) {
    is TimelineRowContent.Item -> c.entry.itemId
    is TimelineRowContent.Work -> c.work.firstItemId
    is TimelineRowContent.Agents -> c.entries.first().itemId
}

fun cellOf(row: TimelineRow, zone: ZoneId, doc: (TimelineRow, String) -> ReplyDoc): Cell {
    val day = row.createdAtMs.takeIf { it > 0 }?.let { Instant.ofEpochMilli(it).atZone(zone).toLocalDate() }
    val card = (row.content as? TimelineRowContent.Item)?.entry?.card
    val items = when {
        card is TimelineCard.Empty -> emptyList()
        card is TimelineCard.Assistant -> replyItems(row, card.reply, doc(row, card.reply.text))
        else -> listOf(RowItem(row))
    }
    return Cell(row, day, items)
}

private fun replyItems(row: TimelineRow, reply: TimelineReply, doc: ReplyDoc): List<FeedItem> {
    if (reply.text.isEmpty()) return emptyList()
    val n = doc.blocks.size
    if (n <= ReplyItem.GROUP) return listOf(ReplyItem(row, reply, doc, 0, n, 0))
    return (0 until n step ReplyItem.GROUP).mapIndexed { part, from -> ReplyItem(row, reply, doc, from, minOf(from + ReplyItem.GROUP, n), part) }
}

/**
 * The list of a thread, top to bottom. A day shows when it changes, and at the top when the thread
 * did not start today. An id seen twice is dropped: the first one wins.
 */
fun assemble(cells: List<Cell>, frame: FeedFrame, today: LocalDate): List<FeedItem> {
    val out = ArrayList<FeedItem>(cells.size + 12)
    val seen = HashSet<String>(cells.size * 2)
    fun add(item: FeedItem) { if (seen.add(item.key)) out.add(item) }
    add(FixedItem(FixedRow.Header))
    if (frame.hasEarlier) add(FixedItem(FixedRow.LoadEarlier))
    if (cells.isEmpty() && !frame.hasEarlier) add(FixedItem(FixedRow.Empty))
    var last: LocalDate? = null
    for (cell in cells) {
        cell.day?.let { day ->
            if (day != last && (last != null || day != today)) add(DayItem(day))
            last = day
        }
        if (cell.row.gap != null) add(GapItem(cell.row.id, cell.row.firstItemId()))
        cell.items.forEach(::add)
        frame.marks[cell.row.lastOrdinal]?.let { add(MarkItem(it)) }
    }
    if (frame.working) add(FixedItem(FixedRow.Working))
    if (frame.compacting) add(FixedItem(FixedRow.Compacting))
    add(FixedItem(FixedRow.GuestShare))
    if (frame.settled) add(FixedItem(FixedRow.Settled))
    add(FixedItem(FixedRow.Background))
    if (frame.handoffPending) add(FixedItem(FixedRow.HandoffPending))
    if (frame.snoozed) add(FixedItem(FixedRow.Lifecycle))
    add(FixedItem(FixedRow.End))
    return out
}
