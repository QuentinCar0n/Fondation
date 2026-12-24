package app.fondation.android.ui.pairing

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.PresenceState
import app.fondation.android.ui.chats.MenuItem
import app.fondation.android.ui.chats.PagedMenu
import app.fondation.android.ui.components.CapsuleTone
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.StatusCapsule
import app.fondation.android.ui.components.StatusMark
import app.fondation.android.ui.components.Tone
import app.fondation.android.ui.components.color
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.tabular
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionLevel

/** The time down, once a second while [counting]. */
@Composable
private fun rememberClock(graph: AppGraph, counting: Boolean): String {
    var text by remember { mutableStateOf("") }
    LaunchedEffect(counting) { while (counting) { text = graph.presence.clock(); delay(1_000) } }
    return text
}

/** True for two seconds after each call of the action: the button waits, a second tap would only start over. */
@Composable
private fun rememberRetry(graph: AppGraph): Pair<Boolean, () -> Unit> {
    val haptics = rememberHaptics()
    var retrying by remember { mutableStateOf(false) }
    LaunchedEffect(retrying) { if (retrying) { delay(2_000); retrying = false } }
    return retrying to { haptics.play(HapticLevel.Tap); retrying = true; graph.launch { repository.retryNow() } }
}

/**
 * The state of the connection under the header of the new chat, the list and a thread: nothing when all is well.
 * [working]: a turn of this thread ran when the machine went away.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun ConnectionChip(graph: AppGraph, navigator: Navigator, modifier: Modifier = Modifier, working: Boolean = false) {
    val p by graph.presence.state.collectAsStateWithLifecycle()
    val account by graph.account.state.collectAsStateWithLifecycle()
    val motion = LocalMotion.current
    val haptics = rememberHaptics()
    val c = Fondation.colors
    var expanded by remember { mutableStateOf(false) }
    var menu by remember { mutableStateOf(false) }
    val unpaired = p.unpaired && account.loaded && !account.signedIn
    val offline = p.level == ConnectionLevel.OFFLINE
    val shows = unpaired || p.backOnline || p.level != ConnectionLevel.CALM
    LaunchedEffect(shows) { if (!shows) expanded = false }
    val clock = rememberClock(graph, p.level == ConnectionLevel.RECONNECTING)
    val (retrying, retry) = rememberRetry(graph)
    val pair = { navigator.open(Route.Welcome) }
    AnimatedVisibility(shows, modifier, enter = fadeIn(), exit = fadeOut()) {
        val title = when {
            unpaired -> stringResource(R.string.connection_none)
            p.level == ConnectionLevel.CALM -> stringResource(R.string.connection_back, p.machine)
            else -> p.title.orEmpty()
        }
        val dot = when {
            unpaired -> c.muted
            p.level == ConnectionLevel.CALM -> c.emerald
            offline -> c.danger
            else -> Tone.NeedsYou.color()
        }
        val success = !unpaired && p.level == ConnectionLevel.CALM
        val seen = stringResource(R.string.connection_last_seen)
        val cause = if (unpaired) stringResource(R.string.failure_unpaired_detail) else p.cause
        val details = stringResource(R.string.connection_details)
        val retryNow = stringResource(R.string.retry_now)
        val connect = stringResource(R.string.connection_connect_mac)
        val relaunch = stringResource(R.string.host_relaunch)
        val spoken = listOfNotNull(title, seen.takeIf { working && offline }, cause.takeIf { expanded && !success }).joinToString(". ")
        Box(Modifier.fillMaxWidth().padding(start = 20.dp, end = 20.dp, top = 4.dp, bottom = 6.dp), Alignment.Center) {
            val shape = RoundedCornerShape(if (expanded) 14.dp else 15.dp)
            Column(
                Modifier.clip(shape).background(c.fg.copy(alpha = 0.06f))
                    .combinedClickable(
                        enabled = !success, onClickLabel = details, onLongClick = { if (!unpaired) menu = true },
                        onClick = { haptics.play(HapticLevel.Tap); expanded = !expanded },
                    )
                    .then(if (motion.reduced) Modifier else Modifier.animateContentSize())
                    .clearAndSetSemantics {
                        contentDescription = spoken
                        liveRegion = LiveRegionMode.Polite
                        if (!success) {
                            onClick(details) { expanded = !expanded; true }
                            customActions = buildList {
                                if (unpaired) add(CustomAccessibilityAction(connect) { pair(); true })
                                else { add(CustomAccessibilityAction(retryNow) { retry(); true }); add(CustomAccessibilityAction(relaunch) { navigator.open(Route.HostActions); true }) }
                            }
                        }
                    }
                    .heightIn(min = 30.dp).padding(start = 12.dp, end = if (success) 12.dp else 4.dp),
                Arrangement.spacedBy(6.dp),
            ) {
                Row(Modifier.heightIn(min = 30.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
                    Box(Modifier.size(6.dp).background(dot, CircleShape))
                    val time = if (p.level == ConnectionLevel.RECONNECTING && !unpaired) "  $clock" else ""
                    val suffix = if (working && offline) " · " + seen.replaceFirstChar(Char::lowercase) else ""
                    Text(
                        title + time + suffix, Modifier.weight(1f, fill = false), style = Type.scaled(13, FontWeight.Medium).tabular(), color = c.fg,
                        maxLines = if (expanded) 3 else 1, overflow = TextOverflow.Ellipsis,
                    )
                    if (!success) ChipButton(
                        stringResource(if (unpaired) R.string.account_connect else if (retrying) R.string.connection_retrying else R.string.retry), !retrying, if (unpaired) pair else retry,
                    )
                }
                if (expanded && !success) {
                    Text(cause, Modifier.padding(end = 8.dp), style = Type.scaled(12.5), color = c.muted)
                    if (!unpaired) Box(Modifier.pressable({ navigator.open(Route.Environments) }).heightIn(min = 28.dp), Alignment.CenterStart) {
                        Text(stringResource(R.string.title_computers), style = Type.scaled(12.5, FontWeight.SemiBold), color = c.primary)
                    }
                }
            }
            val restart = stringResource(R.string.host_restart)
            PagedMenu(menu, { menu = false }) {
                listOf(MenuItem("$relaunch…", Sym.Refresh) { navigator.open(Route.HostActions) }, MenuItem("$restart…", Sym.Sync) { navigator.open(Route.HostActions) })
            }
        }
    }
}

@Composable
private fun ChipButton(text: String, enabled: Boolean, onClick: () -> Unit) =
    Box(Modifier.pressable(onClick, enabled = enabled).heightIn(min = 30.dp).padding(horizontal = 10.dp), Alignment.Center) {
        Text(text, style = Type.scaled(13, FontWeight.SemiBold), color = Fondation.colors.primary, maxLines = 1)
    }

/** One word beside a title, which opens Computers. */
@Composable
fun ConnectionPill(graph: AppGraph, navigator: Navigator, modifier: Modifier = Modifier) {
    val p by graph.presence.state.collectAsStateWithLifecycle()
    AnimatedVisibility(p.level != ConnectionLevel.CALM && !p.unpaired, modifier, enter = fadeIn(), exit = fadeOut()) {
        val opens = stringResource(R.string.connection_opens_computers)
        val title = p.title.orEmpty()
        Row(
            Modifier.pressable({ navigator.open(Route.Environments) }, label = opens).semantics(mergeDescendants = true) { contentDescription = title }.heightIn(min = 44.dp).padding(horizontal = 4.dp),
            Arrangement.spacedBy(4.dp), Alignment.CenterVertically,
        ) {
            StatusMark(if (p.level == ConnectionLevel.OFFLINE) CapsuleTone.Failure else CapsuleTone.Progress)
            Text(p.short.orEmpty(), Modifier.clearAndSetSemantics { }, style = Type.scaled(12, FontWeight.Medium), color = Fondation.colors.muted, maxLines = 1)
        }
    }
}

/** What a full screen waits for. */
enum class WaitingFor(val word: String) { Preview("preview"), Review("review"), Terminal("terminal") }

/** In the middle of a terminal, a review or a file while the machine is away. Nothing when it answers. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun ConnectionNotice(graph: AppGraph, navigator: Navigator, waiting: WaitingFor, modifier: Modifier = Modifier) {
    val p by graph.presence.state.collectAsStateWithLifecycle()
    if (p.connected) return
    val clock = rememberClock(graph, p.level == ConnectionLevel.RECONNECTING)
    val (retrying, retry) = rememberRetry(graph)
    var menu by remember { mutableStateOf(false) }
    val computers = stringResource(R.string.title_computers)
    val opens = stringResource(R.string.connection_opens_computers)
    val again = stringResource(R.string.retry_now)
    Box(modifier.fillMaxSize(), Alignment.Center) {
        if (p.level == ConnectionLevel.CALM) return@Box Spinner()
        Column(Modifier.widthIn(max = 360.dp).padding(horizontal = 24.dp), Arrangement.spacedBy(10.dp), Alignment.CenterHorizontally) {
            Box {
                val offline = p.level == ConnectionLevel.OFFLINE
                StatusCapsule(
                    if (offline) CapsuleTone.Failure else CapsuleTone.Progress, p.title.orEmpty(),
                    if (!offline) Modifier else Modifier.clip(CircleShape)
                        .combinedClickable(onClickLabel = opens, onLongClick = { menu = true }) { navigator.open(Route.Environments) }.semantics { stateDescription = p.cause },
                    detail = clock.takeIf { !offline }, action = stringResource(if (retrying) R.string.connection_retrying_short else R.string.retry), onAction = { if (!retrying) retry() },
                )
                PagedMenu(menu, { menu = false }) {
                    listOf(MenuItem(p.cause, enabled = false), MenuItem(again, Sym.Refresh, run = retry), MenuItem(computers, Sym.Computer) { navigator.open(Route.Environments) })
                }
            }
            Text(stringResource(R.string.connection_loads, waiting.word, p.machine), style = Type.scaled(13), color = Fondation.colors.muted, textAlign = TextAlign.Center)
        }
    }
}
