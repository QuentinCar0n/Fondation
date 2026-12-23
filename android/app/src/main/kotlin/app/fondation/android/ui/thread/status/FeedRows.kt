package app.fondation.android.ui.thread.status

import android.text.format.DateFormat
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.WorkingIndicator
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.rows.FoldMark
import app.fondation.android.ui.thread.rows.LifecycleLine
import app.fondation.android.ui.thread.rows.foldLine
import app.fondation.android.ui.thread.rows.rememberNow
import java.time.LocalDate
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.TimelineWorkingMode
import uniffi.fondation_client_core.TimelineWorkingRow
import uniffi.fondation_client_core.relativeAge
import uniffi.fondation_client_core.snoozeLine

// The rows of a thread that are no message: the days, the buttons that load more, what the agent
// does now, and how the thread stands.

/** The skeleton of the date for a day that is neither today nor yesterday. */
internal fun daySkeleton(day: LocalDate, today: LocalDate): String = if (day.year == today.year) "EEEMMMd" else "yMMMd"

@Composable
fun DayDivider(day: LocalDate, today: LocalDate = LocalDate.now()) {
    val locale: Locale = LocalConfiguration.current.locales[0]
    val text = when (day) {
        today -> stringResource(R.string.today)
        today.minusDays(1) -> stringResource(R.string.yesterday)
        else -> remember(day, today, locale) { DateTimeFormatter.ofPattern(DateFormat.getBestDateTimePattern(locale, daySkeleton(day, today)), locale).format(day) }
    }
    Text(text, Modifier.fillMaxWidth().padding(vertical = 2.dp).semantics { heading() }, style = Type.dynamic(12, FontWeight.Medium), color = Fondation.colors.muted, textAlign = TextAlign.Center)
}

/** "Load earlier activity", "Load skipped activity". */
@Composable
fun HistoryButton(title: String, loadingTitle: String, symbol: Sym, loading: Boolean, onClick: () -> Unit) {
    val c = Fondation.colors
    Box(Modifier.fillMaxWidth().padding(bottom = 12.dp), Alignment.Center) {
        Box(Modifier.heightIn(min = 44.dp).pressable(onClick, enabled = !loading).semantics { contentDescription = title }, Alignment.Center) {
            Row(
                Modifier.background(c.overlay.copy(alpha = 0.08f), CircleShape).border(1.dp, c.overlay.copy(alpha = 0.06f), CircleShape).padding(horizontal = 14.dp, vertical = 8.dp).clearAndSetSemantics {},
                Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
            ) {
                if (loading) Spinner(size = 12) else Symbol(symbol, 12, tint = c.fg)
                Text(if (loading) loadingTitle else title, style = Type.scaled(14, FontWeight.Medium), color = c.fg)
            }
        }
    }
}

/** A thread that has no message yet. */
@Composable
fun EmptyThread(working: Boolean) {
    val c = Fondation.colors
    val pulse = if (working && !LocalMotion.current.reduced) {
        rememberInfiniteTransition(label = "starting").animateFloat(1f, 0.4f, infiniteRepeatable(tween(900), RepeatMode.Reverse), label = "pulse").value
    } else 1f
    Column(Modifier.fillMaxWidth().padding(top = 96.dp, bottom = 24.dp).semantics(mergeDescendants = true) {}, Arrangement.spacedBy(10.dp), Alignment.CenterHorizontally) {
        Symbol(if (working) Sym.Sparkles else Sym.SideChat, 28, Modifier.alpha(pulse), c.tertiary)
        Text(stringResource(if (working) R.string.thread_starting else R.string.no_messages_yet), style = Type.dynamic(17, FontWeight.SemiBold), color = c.muted, textAlign = TextAlign.Center)
        Text(
            stringResource(if (working) R.string.thread_starting_detail else R.string.no_messages_yet_detail), Modifier.widthIn(max = 280.dp),
            style = Type.dynamic(15), color = c.tertiary, textAlign = TextAlign.Center,
        )
    }
}

/** What the agent does now, at the end of the thread. */
@Composable
fun WorkingRow(working: TimelineWorkingRow, providerId: String, threadId: String) {
    val c = Fondation.colors
    val box = Modifier.testTag("b2-thinking-row").heightIn(min = 32.dp)
    when (working.mode) {
        // Nothing proves that the turn still runs: no timer, no motion.
        TimelineWorkingMode.LAST_SEEN -> Row(box.semantics(mergeDescendants = true) {}, Arrangement.spacedBy(7.dp), Alignment.CenterVertically) {
            Box(Modifier.width(16.dp), Alignment.Center) { Symbol(Sym.Clock, 12, tint = c.muted) }
            Text(working.label, style = Type.scaled(13.5f), color = c.muted)
        }
        TimelineWorkingMode.ACTIVITY -> Column(box, Arrangement.Center) {
            var open by rememberSaveable(threadId) { mutableStateOf(false) }
            val detail = working.detail
            Row(
                (if (detail != null) Modifier.foldLine(open, stringResource(R.string.show_step)) { open = !open } else Modifier).heightIn(min = 32.dp),
                Arrangement.spacedBy(7.dp), Alignment.CenterVertically,
            ) {
                WorkingIndicator(providerId, working.startedAtMs, Modifier.weight(1f, fill = false), seed = threadId, style = "fondation", word = working.label)
                if (detail != null) FoldMark(open, 9)
            }
            if (open && detail != null) {
                Text(detail, Modifier.padding(start = 23.dp, bottom = 4.dp), style = Type.scaled(12, design = FontDesign.Monospaced), color = c.muted, maxLines = 3, overflow = TextOverflow.Ellipsis)
            }
        }
        TimelineWorkingMode.INDICATOR -> Row(box.semantics(mergeDescendants = true) {}, Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            WorkingIndicator(providerId, working.startedAtMs, seed = threadId, style = working.indicator.name.lowercase())
            working.detail?.let { Text("· $it", Modifier.weight(1f, fill = false), style = Type.scaled(13), color = c.tertiary, maxLines = 1, overflow = TextOverflow.Ellipsis) }
        }
    }
}

@Composable
fun CompactingFooter() = Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
    LifecycleLine(Sym.Restore, stringResource(R.string.compacting_context))
    Row(Modifier.semantics(mergeDescendants = true) {}, Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
        Spinner(size = 12)
        Text(stringResource(R.string.compacting), style = Type.scaled(12.5f), color = Fondation.colors.muted)
    }
}

/** "Settled 2h ago · Un-settle". */
@Composable
fun SettledLine(settledAtMs: Long, onUnsettle: suspend () -> Unit) {
    val now = rememberNow(60_000)
    EndLine(Sym.CheckCircle, stringResource(R.string.settled_ago, relativeAge(settledAtMs, now)), stringResource(R.string.unsettle), stringResource(R.string.unsettle), 12.5f, onUnsettle)
}

/** "Snoozed, 2h left · Wake now", or "Woke from snooze · Dismiss" once its time has passed. */
@Composable
fun SnoozedLine(untilMs: Long, onWake: suspend () -> Unit) {
    val now = rememberNow(30_000)
    val line = remember(untilMs, now) { snoozeLine(untilMs, now) }
    EndLine(Sym.Alarm, line.label, line.action, line.pending, 12, onWake)
}

@Composable
private fun EndLine(symbol: Sym, text: String, action: String, pending: String, size: Number, run: suspend () -> Unit) {
    val c = Fondation.colors
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    Row(Modifier.padding(horizontal = 4.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
        Symbol(symbol, 12, tint = c.muted)
        Text(text, style = Type.scaled(size, FontWeight.Medium).tabular(), color = c.muted)
        Text("·", Modifier.clearAndSetSemantics {}, style = Type.scaled(size), color = c.muted)
        LinkButton(if (busy) pending else action, { busy = true; scope.launch { run(); busy = false } }, size = size, weight = FontWeight.Medium, color = c.fg, enabled = !busy)
    }
}
