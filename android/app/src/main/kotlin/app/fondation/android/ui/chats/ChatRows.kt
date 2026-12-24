package app.fondation.android.ui.chats

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.ProjectIcon
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.Tone
import app.fondation.android.ui.components.color
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.composer.ProviderLogo
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import kotlinx.coroutines.delay
import uniffi.fondation_client_core.ChatPullRequest
import uniffi.fondation_client_core.ChatRow
import uniffi.fondation_client_core.ThreadPressure
import uniffi.fondation_client_core.ChatShelf
import uniffi.fondation_client_core.ChatStatus
import uniffi.fondation_client_core.elapsedShortBetween

/** Where a row is: under a project its status has a wider column; a flat row names its project. */
enum class RowPlace { Chats, Project, Flat }

/** What the setting "Thread rows" shows. */
data class RowShows(val time: Boolean = true, val pullRequest: Boolean = true, val twoLines: Boolean = false, val provider: Boolean = true)

@Composable
@ReadOnlyComposable
fun ChatStatus.color(): Color {
    val c = Fondation.colors
    return when (this) {
        ChatStatus.CONNECTING, ChatStatus.RECONNECTING, ChatStatus.OFFLINE -> c.muted
        ChatStatus.NEEDS_YOU -> Tone.NeedsYou.color()
        ChatStatus.SETTING_UP, ChatStatus.WORKING, ChatStatus.GOAL, ChatStatus.WOKE -> c.sky
        ChatStatus.LIMITED -> c.warning
        ChatStatus.FAILED -> c.danger
        ChatStatus.DONE -> c.emerald
    }
}

/** A small mark for what asks for attention. A finished turn and a lost connection draw nothing. */
@Composable
private fun StatusGlyph(status: ChatStatus?) {
    when (status) {
        ChatStatus.WORKING, ChatStatus.GOAL, ChatStatus.SETTING_UP -> Spinner(size = 12, color = Fondation.colors.sky)
        ChatStatus.NEEDS_YOU, ChatStatus.LIMITED, ChatStatus.FAILED -> Box(Modifier.size(8.dp).background(status.color(), CircleShape))
        ChatStatus.WOKE -> Symbol(Sym.Alarm, 9, tint = Fondation.colors.sky)
        else -> Unit
    }
}

@Composable
private fun rememberSeconds(running: Boolean): Long {
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(running) { while (running) { now = System.currentTimeMillis(); delay(1_000 - now % 1_000) } }
    return now
}

/** The title and one quiet line: status, time, project, issue and pull request. */
@Composable
fun ChatRowView(
    row: ChatRow, place: RowPlace, shows: RowShows, issues: List<IssueLink>, selected: Boolean?, modifier: Modifier = Modifier, pressure: ThreadPressure? = null, otherProvider: Boolean = false,
    onIssues: () -> Unit = {}, onPullRequest: (Long) -> Unit = {},
) {
    val c = Fondation.colors
    val hangs = place != RowPlace.Project && selected == null
    val faded = row.shelf == ChatShelf.SNOOZED || row.shelf == ChatShelf.SETTLED
    Row(
        modifier.fillMaxWidth().alpha(if (faded) 0.55f else 1f).heightIn(min = 56.dp).padding(start = if (hangs) 4.dp else 20.dp, end = 20.dp, top = 8.dp, bottom = 8.dp),
        Arrangement.spacedBy(if (place == RowPlace.Project) 12.dp else if (hangs) 4.dp else 10.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.width(if (hangs) 12.dp else 24.dp), Alignment.Center) {
            if (selected == null) StatusGlyph(row.status)
            else Symbol(if (selected) Sym.CheckCircleFilled else Sym.Ring, 18, tint = if (selected) c.primary else c.tertiary)
        }
        Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(
                    row.title.ifBlank { stringResource(R.string.untitled_thread) }, Modifier.weight(1f), style = Type.scaled(16), color = c.fg,
                    maxLines = if (selected != null || shows.twoLines) 2 else 1, overflow = TextOverflow.Ellipsis,
                )
                pressure?.let { PressureMark(it) }
                if (otherProvider && shows.provider) Box(Modifier.alpha(0.7f)) { ProviderLogo(row.providerInstanceId, 14) }
                if (row.pinned && place != RowPlace.Flat) Symbol(Sym.PinFilled, 10, tint = c.tertiary)
            }
            SecondLine(row, place, shows, issues, onIssues, onPullRequest)
        }
    }
}

/** The agent of this thread weighs on a machine that is short of memory or processors. */
@Composable
private fun PressureMark(p: ThreadPressure) {
    var open by remember { mutableStateOf(false) }
    Box(Modifier.pressable({ open = true }).semantics { contentDescription = p.detail }.padding(horizontal = 4.dp)) { Symbol(Sym.Warning, 11, tint = Fondation.colors.warning) }
    if (open) app.fondation.android.ui.components.InfoAlert(p.title, p.detail) { open = false }
}

@Composable
private fun SecondLine(row: ChatRow, place: RowPlace, shows: RowShows, issues: List<IssueLink>, onIssues: () -> Unit, onPullRequest: (Long) -> Unit) {
    val c = Fondation.colors
    val style = Type.scaled(13)
    val start = row.timerStartMs.takeIf { row.error == null }
    val snoozed = row.shelf == ChatShelf.SNOOZED
    val words: Pair<String, Color>? = when {
        snoozed -> stringResource(R.string.chat_snoozed_for, row.time) to c.sky
        row.error != null -> row.error!! to c.danger
        start != null -> "${row.statusLabel} ${elapsedShortBetween(start, rememberSeconds(true))}" to c.sky
        // The list says once that the machine is away; a finished turn is the quiet default.
        else -> when (val s = row.status) {
            null, ChatStatus.DONE, ChatStatus.CONNECTING, ChatStatus.RECONNECTING, ChatStatus.OFFLINE -> null
            ChatStatus.LIMITED -> stringResource(R.string.chat_usage_limit) to s.color()
            else -> row.statusLabel.orEmpty() to s.color()
        }
    }
    Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
        words?.let { (text, ink) -> Text(text, Modifier.weight(1f, fill = false), style = style.tabular(), color = ink, maxLines = 1, overflow = TextOverflow.Ellipsis) }
        if (!snoozed && start == null && shows.time) {
            if (words != null) Dot()
            Text(row.time, style = style, color = c.muted, maxLines = 1)
        }
        if (place == RowPlace.Flat && row.projectName != null && row.projectId != app.fondation.android.ui.components.NO_PROJECT_ID) {
            Dot()
            Text(row.projectName!!, Modifier.weight(1f, fill = false), style = style, color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Spacer(Modifier.weight(0.001f))
        IssueChip(issues, onIssues)
        row.pullRequest?.takeIf { shows.pullRequest }?.let { PullRequestChip(it, onPullRequest) }
    }
}

@Composable
private fun Dot() = Box(Modifier.padding(horizontal = 1.dp).size(3.dp).background(Fondation.colors.tertiary, CircleShape))

@Composable
private fun LinkChip(symbol: Sym, text: String, spoken: String, ink: Color, onClick: () -> Unit) = Row(
    Modifier.pressable(onClick).semantics { contentDescription = spoken }.padding(horizontal = 4.dp),
    Arrangement.spacedBy(3.dp), Alignment.CenterVertically,
) {
    Symbol(symbol, 11, tint = ink)
    Text(text, style = Type.scaled(13).tabular(), color = ink, maxLines = 1)
}

@Composable
private fun PullRequestChip(pr: ChatPullRequest, onOpen: (Long) -> Unit) {
    val c = Fondation.colors
    val ink = when (pr.state) { "merged" -> c.indigo; "closed" -> c.danger; else -> c.emerald }
    LinkChip(Sym.PullRequest, "${pr.number}", stringResource(R.string.chat_pull_request, pr.number.toLong()), ink) { onOpen(pr.number.toLong()) }
}

@Composable
private fun IssueChip(links: List<IssueLink>, onOpen: () -> Unit) {
    if (links.isEmpty()) return
    val one = links.singleOrNull()
    LinkChip(Sym.Issue, one?.key ?: "${links.size}", issueLabel(links), Fondation.colors.emerald, onOpen)
}

@Composable
fun issueLabel(links: List<IssueLink>): String =
    links.singleOrNull()?.let { stringResource(R.string.chat_open_issue, it.key) } ?: stringResource(R.string.chat_linked_issues, links.size)

/** Title of a section. With [folded] it folds, and its arrow turns. */
@Composable
fun SectionHeader(title: String, modifier: Modifier = Modifier, folded: Boolean? = null, count: String? = null, trailing: @Composable RowScope.() -> Unit = {}) {
    val c = Fondation.colors
    Row(
        modifier.fillMaxWidth().padding(start = 20.dp, end = 12.dp, top = 16.dp).heightIn(min = 32.dp),
        Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
    ) {
        Row(Modifier.weight(1f).semantics { heading() }, Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            Text(title, style = Type.scaled(15, FontWeight.SemiBold), color = c.muted)
            if (folded != null && count == null) FoldArrow(folded, 10)
        }
        count?.let { Text(it, style = Type.scaled(13).tabular(), color = c.muted) }
        if (folded != null && count != null) FoldArrow(folded, 12, Modifier.padding(end = 8.dp))
        trailing()
    }
}

@Composable
fun FoldArrow(folded: Boolean, size: Int, modifier: Modifier = Modifier) {
    val angle by animateFloatAsState(if (folded) 0f else 90f, LocalMotion.current.snappy(), label = "fold")
    Symbol(Sym.Forward, size, modifier.rotate(angle), Fondation.colors.tertiary)
}

/** Compact row of a project. Its count and its last activity are for TalkBack; the eye has the dot. */
@Composable
fun ProjectHeader(id: String, name: String, dot: Color?, folded: Boolean?, modifier: Modifier = Modifier) {
    Row(
        modifier.fillMaxWidth().heightIn(min = 48.dp).padding(start = 20.dp, end = 16.dp),
        Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
        ProjectIcon(name, 24.dp, projectId = id)
        Row(Modifier.weight(1f), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
            Text(name, Modifier.weight(1f, fill = false), style = Type.scaled(16, FontWeight.Medium), color = Fondation.colors.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
            dot?.let { Box(Modifier.size(6.dp).background(it, CircleShape)) }
        }
        if (folded != null) FoldArrow(folded, 11)
    }
}

/** "Show all 12", "Show less", "Show 25 more". */
@Composable
fun MoreRow(label: String, indent: Int, onClick: () -> Unit, spoken: String = label) = Box(
    Modifier.fillMaxWidth().pressable(onClick).semantics { contentDescription = spoken }.heightIn(min = 44.dp).padding(start = indent.dp, end = 20.dp),
    Alignment.CenterStart,
) { Text(label, style = Type.scaled(14), color = Fondation.colors.muted) }

/** Row at the top of the page: Health, Archived chats, Search. */
@Composable
fun DestinationRow(symbol: Sym, title: String, onClick: () -> Unit, value: String? = null) {
    val c = Fondation.colors
    val spoken = listOfNotNull(title, value).joinToString(", ")
    Row(
        Modifier.fillMaxWidth().pressable(onClick).semantics { contentDescription = spoken }.heightIn(min = 46.dp).padding(horizontal = 20.dp),
        Arrangement.spacedBy(14.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.width(24.dp), Alignment.Center) { Symbol(symbol, 18, tint = c.fg) }
        Text(title, style = Type.scaled(17), color = c.fg, maxLines = 1)
        value?.let { Text(it, style = Type.scaled(15).tabular(), color = c.fg.copy(alpha = 0.7f)) }
    }
}
