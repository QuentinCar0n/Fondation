package app.fondation.android.ui.composer

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.long
import app.fondation.android.data.objects
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import app.fondation.android.ui.approvals.RequestColors
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.rows.rememberNow
import app.fondation.android.ui.thread.text
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import kotlin.math.roundToInt
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull
import uniffi.fondation_client_core.ExtensionStatus
import uniffi.fondation_client_core.usageCountdown

data class LimitWindow(val label: String, val remaining: Int, val resetsAtMs: Long?)
data class LimitAccount(val label: String, val windows: List<LimitWindow>)
/** The limits of the provider of a thread. No account: it has not reported any yet. */
data class LimitsReport(val pool: String, val accounts: List<LimitAccount>)

/** The pool of [driver] in the answer of `/api/usage/limits`; null when it is not there. */
internal fun limitsReport(json: String, driver: String?): LimitsReport? {
    val pool = parseObject(json)?.objects("pools")?.firstOrNull { it.string("driver") == driver } ?: return null
    return LimitsReport(pool.string("label").orEmpty(), pool.objects("accounts").map { a ->
        LimitAccount(a.string("label").orEmpty(), a.objects("windows").map { w ->
            val used = (w["used_percent"] as? JsonPrimitive)?.doubleOrNull ?: 0.0
            LimitWindow(w.string("label").orEmpty(), (100 - used).roundToInt().coerceIn(0, 100), w.long("resets_at_ms"))
        })
    })
}

fun exactTime(ms: Long): String {
    val at = Instant.ofEpochMilli(ms).atZone(ZoneId.systemDefault())
    val time = DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).format(at)
    return if (at.toLocalDate() == java.time.LocalDate.now()) time else DateTimeFormatter.ofPattern("EEE d MMM").format(at) + ", " + time
}

@Composable
private fun NoticeCard(modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    val p = Fondation.colors.panel
    Column(modifier.padding(horizontal = 16.dp).fillMaxWidth().background(p.card, RoundedCornerShape(20.dp)).border(1.dp, p.hairline, RoundedCornerShape(20.dp)).padding(16.dp), Arrangement.spacedBy(8.dp)) { content() }
}

/** What stands over the composer of a thread: the policy, the reports sent, the limits asked for. */
@Composable
fun ComposerNotices(state: ComposerState, choices: MachineChoices, mode: String, onMode: (String) -> Unit, onDismissFeedback: (String) -> Unit, onCloseLimits: () -> Unit) {
    val c = Fondation.colors
    uniffi.fondation_client_core.modeNotice(mode, choices.organization, choices.ceiling)?.let { notice ->
        Column(Modifier.testTag("fd.composer.policy").padding(horizontal = 16.dp).fillMaxWidth(), Arrangement.spacedBy(8.dp)) {
            Text(notice.text, style = Type.dynamic(13), color = c.muted)
            CapsuleButton(notice.button, { onMode(notice.mode) }, Modifier.fillMaxWidth(), size = 15)
        }
    }
    val copy = rememberCopy()
    state.feedback.forEach { f ->
        NoticeCard(Modifier.testTag("fd.composer.feedback")) {
            Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
                val title = when { f.sending -> R.string.sending_feedback; f.sentId != null -> R.string.feedback_sent; else -> R.string.feedback_failed }
                Text(stringResource(title, f.vendor), Modifier.weight(1f).semantics { liveRegion = LiveRegionMode.Polite }, style = Type.scaled(14), color = c.panel.fg)
                if (!f.sending) SymbolButton(Sym.Close, stringResource(R.string.dismiss_feedback), { onDismissFeedback(f.id) }, size = 14, box = 28)
            }
            f.sentId?.let { SelectionContainer { Text(stringResource(R.string.feedback_thread_id, it), style = Type.scaled(12), color = c.panel.fgMuted) } }
            f.failure?.let { SelectionContainer { Text(it.text(), style = Type.scaled(12), color = c.panel.fgMuted) } }
            f.sentId?.let { LinkButton(stringResource(R.string.copy_id), { copy(it) }, Modifier.fillMaxWidth(), size = 16, weight = FontWeight.Medium, color = RequestColors.primaryText) }
        }
    }
    state.limits?.let { LimitsPanel(it, onCloseLimits) }
}

@Composable
private fun LimitsPanel(report: LimitsReport, onClose: () -> Unit) {
    val p = Fondation.colors.panel
    val now = rememberNow(30_000)
    val close: @Composable () -> Unit = { SymbolButton(Sym.Close, stringResource(R.string.dismiss_limits), onClose, size = 14, box = 28) }
    Column(
        Modifier.testTag("fd.composer.limits").padding(horizontal = 16.dp).fillMaxWidth().heightIn(max = 260.dp).background(p.card, RoundedCornerShape(20.dp)).border(1.dp, p.hairline, RoundedCornerShape(20.dp)).verticalScroll(rememberScrollState()),
    ) {
        if (report.accounts.isEmpty()) {
            Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 12.dp), verticalAlignment = Alignment.CenterVertically) { Text(stringResource(R.string.usage_limits), Modifier.weight(1f), style = Type.scaled(16), color = p.fg); close() }
            Text(stringResource(R.string.no_limits_yet, report.pool), Modifier.padding(horizontal = 16.dp, vertical = 12.dp), style = Type.scaled(12), color = p.fgMuted)
        }
        report.accounts.forEachIndexed { i, account ->
            if (i > 0) Box(Modifier.fillMaxWidth().height(1.dp).background(p.hairline))
            Column(Modifier.fillMaxWidth().padding(16.dp), Arrangement.spacedBy(10.dp)) {
                Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
                    Symbol(Sym.SparklesFilled, 14, tint = p.fg)
                    Text(report.pool, style = Type.scaled(15, FontWeight.Medium), color = p.fg)
                    Text(if (account.label != report.pool) "· ${account.label}" else "", Modifier.weight(1f), style = Type.scaled(13), color = p.fgMuted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    if (i == 0) close()
                }
                account.windows.forEach { WindowLine(it, now) }
            }
        }
    }
}

@Composable
private fun WindowLine(w: LimitWindow, now: Long) {
    val c = Fondation.colors
    Column(Modifier.semantics(mergeDescendants = true) {}, Arrangement.spacedBy(4.dp)) {
        Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween) {
            Text(w.label, style = Type.scaled(14), color = c.panel.fg)
            Text(stringResource(R.string.percent_left, w.remaining), style = Type.scaled(14).tabular(), color = c.panel.fg)
        }
        Box(Modifier.fillMaxWidth().height(6.dp).background(c.panel.fg.copy(alpha = 0.1f), CircleShape)) {
            Box(Modifier.fillMaxWidth(w.remaining / 100f).fillMaxHeight().background(c.emerald, CircleShape))
        }
        w.resetsAtMs?.let { at ->
            val left = usageCountdown(at, now)
            Text(if (at <= now) stringResource(R.string.resets_now) else stringResource(R.string.resets_in, left.orEmpty(), exactTime(at)), style = Type.scaled(12), color = c.panel.fgMuted)
        }
    }
}

/** What an extension of the thread says of itself. A tap gives the whole text. */
@Composable
fun ExtensionPill(status: ExtensionStatus) {
    val c = Fondation.colors
    var open by remember { mutableStateOf(false) }
    Row(
        Modifier.testTag("fd.composer.pi").heightIn(min = 44.dp).pressable({ open = true }, label = stringResource(R.string.shows_pi_status)).background(c.chip, CircleShape).padding(horizontal = 14.dp),
        Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
    ) {
        Text(status.line, Modifier.weight(1f, fill = false), style = Type.scaled(12, FontWeight.Medium), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Symbol(Sym.ExpandDown, 10, tint = c.muted)
    }
    if (open) InfoAlert("Pi", status.detail) { open = false }
}

const val SHARING_LIMIT = "subscription_sharing_usage_limit_exceeded"
const val SHARING_WORKSPACE_LIMIT = "subscription_sharing_workplace_individual_usage_limit_exceeded"
const val CHATGPT_USAGE = "https://chatgpt.com/#settings/Usage"

/** The ChatGPT plan the account shares reached its limit. */
@Composable
fun ChatGptLimitCard(workspace: Boolean, resetsAtMs: Long?) {
    val c = Fondation.colors
    val context = LocalContext.current
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    var copied by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf<Int?>(null) }
    val request = stringResource(R.string.chatgpt_admin_request)
    Row(
        Modifier.testTag("fd.composer.chatgpt").padding(horizontal = 12.dp).fillMaxWidth().background(c.screen, RoundedCornerShape(12.dp)).border(1.dp, c.warning.copy(alpha = 0.25f), RoundedCornerShape(12.dp)).padding(12.dp), Arrangement.spacedBy(8.dp),
    ) {
        ProviderLogo("codex", 16)
        Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
            Text(stringResource(R.string.chatgpt_limit), style = Type.scaled(14, FontWeight.Medium), color = c.fg)
            resetsAtMs?.takeIf { it > System.currentTimeMillis() }?.let { Text(stringResource(R.string.back_at, exactTime(it)), style = Type.scaled(13), color = c.muted) }
            Text(stringResource(if (!workspace) R.string.chatgpt_review else if (copied) R.string.chatgpt_copied else R.string.chatgpt_workspace), style = Type.scaled(13), color = c.muted)
            if (workspace) LinkButton(stringResource(R.string.chatgpt_copy_request), {
                copied = runCatching { clipboard.setText(AnnotatedString(request)) }.isSuccess
                failure = if (copied) null else R.string.chatgpt_copy_failed
            }, size = 14) else LinkButton(stringResource(R.string.manage_usage), { failure = if (openChatGpt(context)) null else R.string.chatgpt_not_opened }, size = 14)
            failure?.let { Text(stringResource(it), style = Type.scaled(13), color = c.danger) }
        }
    }
}

internal fun openChatGpt(context: android.content.Context): Boolean = runCatching {
    context.startActivity(android.content.Intent(android.content.Intent.ACTION_VIEW, android.net.Uri.parse(CHATGPT_USAGE)).addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK))
}.isSuccess
