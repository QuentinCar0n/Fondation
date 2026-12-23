package app.fondation.android.ui.thread.status

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.Tone
import app.fondation.android.ui.components.color
import app.fondation.android.ui.components.glass
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.rows.rememberNow
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ThreadStatusKind
import uniffi.fondation_client_core.ThreadStatusLine
import uniffi.fondation_client_core.elapsedTimer

/** "Stopping…", then "Not responding to Stop" with a way out. */
@Composable
fun StopPill(stop: StopState, running: Boolean, onForce: () -> Unit) {
    if (!stop.pending || !(running || stop.alive)) return
    val c = Fondation.colors
    var asked by remember { mutableStateOf(false) }
    Row(Modifier.testTag("fd.thread.stopPill").glass(CircleShape).heightIn(min = 44.dp).padding(horizontal = 14.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        if (stop.unresponsive) Symbol(Sym.Warning, 13, tint = c.warning) else Spinner(size = 16)
        Text(stringResource(if (stop.unresponsive) R.string.not_responding_to_stop else R.string.stopping), style = Type.scaled(12, FontWeight.Medium), color = c.fg, maxLines = 1)
        if (stop.unresponsive) {
            val label = stringResource(R.string.force_stop_agent)
            Box(Modifier.heightIn(min = 44.dp).pressable({ asked = true }, enabled = !stop.forcing).semantics { contentDescription = label }, Alignment.Center) {
                Text(
                    stringResource(if (stop.forcing) R.string.force_stopping else R.string.force_stop),
                    Modifier.background(c.panel.pill, CircleShape).heightIn(min = 28.dp).padding(horizontal = 10.dp, vertical = 6.dp).clearAndSetSemantics {}, style = Type.scaled(12, FontWeight.Medium), color = c.fg,
                )
            }
        }
    }
    if (asked) FondationAlert(
        stringResource(R.string.force_stop_question), stringResource(R.string.force_stop_detail), { asked = false },
        listOf(AlertButton(stringResource(R.string.force_stop), destructive = true, run = onForce)), cancel = stringResource(R.string.cancel),
    )
}

/**
 * The state of the thread above the composer, when nothing on screen says it. A tap goes to the
 * end. [spoken] is what TalkBack says once at each change, without the timer.
 */
@Composable
fun StatusStrip(strip: ThreadStatusLine?, spoken: ThreadStatusLine?, onJump: () -> Unit) {
    val view = LocalView.current
    val words = spoken?.announcement
    var said by remember { mutableStateOf(words) }
    LaunchedEffect(words) {
        @Suppress("DEPRECATION") // The one call that speaks without a node on screen: the strip is often hidden.
        if (words != null && words != said) view.announceForAccessibility(words)
        said = words
    }
    val motion = LocalMotion.current
    AnimatedContent(
        strip, contentKey = { it?.let { l -> l.title + l.detail } },
        transitionSpec = { (if (motion.reduced) fadeIn(motion.fade()) else fadeIn(motion.snappy()) + slideInVertically(motion.snappy()) { it }) togetherWith fadeOut(motion.fade()) },
        label = "status",
    ) { line -> if (line != null) Strip(line, onJump) else Box(Modifier) }
}

@Composable
private fun Strip(line: ThreadStatusLine, onJump: () -> Unit) {
    val c = Fondation.colors
    val readOnly = line.kind == ThreadStatusKind.READ_ONLY
    val hint = stringResource(R.string.shows_end_of_thread)
    val needs = Tone.NeedsYou.color()
    val ink = when { line.needsYou -> needs; line.kind == ThreadStatusKind.FAILED -> c.danger; line.stale -> c.fg.copy(alpha = 0.75f); else -> c.fg }
    val started = line.startedAtMs.takeIf { line.kind == ThreadStatusKind.WORKING && !line.stale }
    val now = rememberNow(if (started != null) 1_000 else null)
    val parts = listOfNotNull(started?.let { elapsedTimer(((now - it) / 1000).coerceAtLeast(0)) }, line.detail)
    Box(Modifier.testTag("fd.thread.statusLine").heightIn(min = 44.dp).then(if (readOnly) Modifier else Modifier.pressable(onJump, label = hint)).semantics(mergeDescendants = true) { contentDescription = line.announcement }, Alignment.Center) {
        Row(
            Modifier.background(if (c.dark) Color(0xFF262626) else Color(0xFFF5F5F5), CircleShape).border(Dimens.hairline, c.fg.copy(alpha = if (c.dark) 0.14f else 0.1f), CircleShape)
                .heightIn(min = 32.dp).padding(horizontal = 12.dp, vertical = 4.dp).clearAndSetSemantics {},
            Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
        ) {
            when {
                line.stale || line.kind == ThreadStatusKind.WORKING -> Box(Modifier.size(6.dp).background(c.muted, CircleShape))
                line.needsYou -> Box(Modifier.size(7.dp).background(needs, CircleShape))
                readOnly -> Symbol(Sym.Lock, 12, tint = c.muted)
                else -> Symbol(Sym.Error, 12, tint = c.danger)
            }
            Text(
                buildAnnotatedString {
                    withStyle(SpanStyle(ink, fontWeight = FontWeight.SemiBold)) { append(line.title) }
                    parts.forEach { append(" · $it") }
                },
                style = Type.scaled(13).tabular(), color = c.fg.copy(alpha = 0.75f), maxLines = 1, overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

/** In place of the composer of an archived thread. */
@Composable
fun ArchivedBar(onUnarchive: suspend () -> String?) {
    val c = Fondation.colors
    val scope = rememberCoroutineScope()
    var working by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf<String?>(null) }
    Column(
        Modifier.testTag("fd.thread.archivedBar").fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp).background(c.fg.copy(alpha = 0.045f), RoundedCornerShape(18.dp)).padding(horizontal = 16.dp, vertical = 12.dp),
        Arrangement.spacedBy(6.dp),
    ) {
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
            Symbol(Sym.Archive, 15, tint = c.muted)
            Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                Text(stringResource(R.string.archived), style = Type.scaled(15, FontWeight.SemiBold), color = c.fg)
                Text(stringResource(R.string.unarchive_to_send), style = Type.scaled(14), color = c.muted)
            }
            Box(Modifier.testTag("fd.thread.unarchive").heightIn(min = 44.dp).pressable({ working = true; scope.launch { failure = onUnarchive(); working = false } }, enabled = !working), Alignment.Center) {
                Text(stringResource(R.string.unarchive), Modifier.background(c.fg.copy(alpha = 0.08f), CircleShape).padding(horizontal = 12.dp, vertical = 6.dp), style = Type.scaled(15, FontWeight.Medium), color = c.fg)
            }
        }
        failure?.let { Text(it, style = Type.scaled(14), color = c.danger) }
    }
}
