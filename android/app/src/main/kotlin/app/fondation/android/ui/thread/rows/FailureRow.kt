package app.fondation.android.ui.thread.rows

import android.content.Intent
import android.net.Uri
import android.text.format.DateFormat
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.RetryButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.rgb
import app.fondation.android.ui.thread.TimelineActions
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlinx.coroutines.delay
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineFailure
import uniffi.fondation_client_core.timelineFailureAge

/** "Dec 14" in the order and the language of the phone. */
internal fun shortDay(atMs: Long, skeleton: String = "MMMd"): String =
    DateTimeFormatter.ofPattern(DateFormat.getBestDateTimePattern(Locale.getDefault(), skeleton)).format(Instant.ofEpochMilli(atMs).atZone(ZoneId.systemDefault()))

/** A turn that failed: what happened, why, and what can be done. No card: a quiet amber sign. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun FailureRow(entry: TimelineEntry, failure: TimelineFailure, actions: TimelineActions) {
    val c = Fondation.colors
    val context = LocalContext.current
    var open by rememberSaveable(entry.itemId) { mutableStateOf(false) }
    val reason = failure.resetsAtMs?.let { stringResource(R.string.resets_at, rememberClock(it)) } ?: failure.reason
    val times = stringResource(R.string.n_times, failure.count.toInt())
    val spoken = "${failure.title}: $reason" + if (failure.count > 1u) ", $times" else ""
    val amber = if (c.dark) rgb(0xDBA861) else rgb(0xA86B14)
    val stacked = LocalDensity.current.fontScale >= 1.5f
    Row(Modifier.fillMaxWidth().padding(horizontal = 2.dp, vertical = 4.dp).semantics { contentDescription = spoken }.testTag("timeline-failure-row"), Arrangement.spacedBy(6.dp)) {
        Box(Modifier.width(24.dp).padding(top = 1.dp), Alignment.Center) {
            Symbol(if (failure.isRestart) Sym.Refresh else if (failure.resetsAtMs != null || failure.code.trim().lowercase() in UsageCodes) Sym.Clock else Sym.Warning, 14, tint = amber)
        }
        Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
            val title: @Composable (Modifier) -> Unit = { Text(failure.title, it, style = Type.dynamic(15, FontWeight.SemiBold), color = c.fg, maxLines = if (stacked) Int.MAX_VALUE else 2, overflow = TextOverflow.Ellipsis) }
            val now = rememberNow(60_000)
            val age = remember(now, entry.createdAtMs) { timelineFailureAge(entry.createdAtMs, now) } ?: shortDay(entry.createdAtMs)
            val meta: @Composable () -> Unit = { Text(if (failure.count > 1u) "$times · $age" else age, style = Type.dynamic(12.5f), color = c.muted) }
            if (stacked) { title(Modifier); meta() } else Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) { title(Modifier.weight(1f)); meta() }
            SelectionContainer { Text(reason, style = Type.dynamic(14), color = c.muted) }
            FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.Center, itemVerticalAlignment = Alignment.CenterVertically) {
                if (failure.retry != null) RetryButton({ actions.retry(failure) })
                failure.verificationUrl?.let { url ->
                    LinkButton(stringResource(R.string.verify_account), { runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) } }, size = 13, weight = FontWeight.Medium, color = c.muted)
                }
                val label = stringResource(if (open) R.string.hide_details else R.string.show_details)
                Row(Modifier.heightIn(min = 44.dp).pressable({ open = !open }).semantics { contentDescription = label }, Arrangement.spacedBy(3.dp), Alignment.CenterVertically) {
                    Text(stringResource(R.string.details), style = Type.scaled(13, FontWeight.Medium), color = c.muted)
                    FoldMark(open, 9, tint = c.muted)
                }
            }
            if (open) FailureDetails(failure.details + "\n" + stringResource(R.string.failure_time, Instant.ofEpochMilli(entry.createdAtMs).toString()))
        }
    }
}

private val UsageCodes = setOf("usage_limit", "paused_usage_limit", "quota", "monthly_limit", "run_quota", "subscription_sharing_usage_limit_exceeded")

@Composable
private fun FailureDetails(text: String) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val haptics = rememberHaptics()
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(1_600); copied = false } }
    val label = stringResource(if (copied) R.string.copied else R.string.copy_details)
    DetailBox {
        SelectableDetail(text, mono = true)
        LinkButton(
            stringResource(if (copied) R.string.copied else R.string.copy), { clipboard.setText(AnnotatedString(text)); haptics.play(HapticLevel.Tap); copied = true },
            Modifier.semantics { contentDescription = label }, size = 13,
        )
    }
}
