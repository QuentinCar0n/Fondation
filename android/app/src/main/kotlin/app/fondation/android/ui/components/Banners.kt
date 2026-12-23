package app.fondation.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.FixedColors
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type

/** What failed, a copy button, "Try again" when [onRetry] can do it, and a close button. */
@Composable
fun ErrorBanner(message: String, onDismiss: () -> Unit, modifier: Modifier = Modifier, onRetry: (() -> Unit)? = null) {
    val c = Fondation.colors
    val copy = rememberCopy()
    val report = stringResource(R.string.error_report, message)
    val group = stringResource(R.string.error)
    Row(
        modifier.fillMaxWidth().semantics { contentDescription = group }
            .background(c.danger.copy(alpha = 0.08f), Shapes.banner)
            .border(1.dp, c.danger.copy(alpha = 0.3f), Shapes.banner)
            .padding(start = 14.dp, end = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Symbol(Sym.Error, 13, Modifier.padding(top = 14.dp, end = 6.dp), c.danger)
        Text(
            message, Modifier.weight(1f).padding(vertical = 13.dp), style = Type.scaled(13), color = c.panel.fg,
            maxLines = 4, overflow = TextOverflow.Ellipsis,
        )
        SymbolButton(Sym.Copy, stringResource(R.string.copy_request_for_admin), { copy(report) }, size = 12, box = 28)
        onRetry?.let { LinkButton(stringResource(R.string.try_again), it, Modifier.padding(horizontal = 4.dp), size = 13) }
        SymbolButton(Sym.Close, stringResource(R.string.dismiss_error), onDismiss, size = 12, box = 28)
    }
}

/** After /clear: the next message starts a new session. */
@Composable
fun FreshSessionBanner(onKeep: () -> Unit, modifier: Modifier = Modifier) {
    val p = Fondation.colors.panel
    Row(
        modifier.fillMaxWidth().background(p.pill, Shapes.banner).padding(start = 12.dp, end = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Symbol(Sym.Refresh, 12, Modifier.padding(top = 14.dp), p.fgMuted)
        Text(stringResource(R.string.fresh_session), Modifier.weight(1f).padding(vertical = 13.dp), style = Type.scaled(13), color = p.fg)
        SymbolButton(Sym.Close, stringResource(R.string.keep_current_session), onKeep, size = 12, box = 28)
    }
}

/** One link of a usage limit card. */
data class LimitAction(val label: String, val enabled: Boolean = true, val run: () -> Unit)

/**
 * The provider's limit was reached: when it comes back and what can be done. The texts and the
 * offers come from the thread area, which knows the accounts and the reset time.
 */
@Composable
fun UsageLimitCard(
    message: String,
    modifier: Modifier = Modifier,
    accounts: List<LimitAction> = emptyList(),
    recovery: List<LimitAction> = emptyList(),
    error: String? = null,
) {
    val c = Fondation.colors
    Row(
        modifier.fillMaxWidth().background(c.screen, Shapes.banner).border(1.dp, c.warning.copy(alpha = 0.25f), Shapes.banner).padding(12.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Symbol(Sym.Gauge, 13, Modifier.padding(top = 2.dp), c.warning)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(message, style = Type.scaled(14), color = c.warning)
            accounts.forEach { LinkButton(it.label, it.run, size = 14, weight = FontWeight.Medium, enabled = it.enabled) }
            if (recovery.isNotEmpty()) {
                Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                    recovery.forEach { LinkButton(it.label, it.run, size = 14, weight = FontWeight.Medium, enabled = it.enabled) }
                }
            }
            error?.let { Text(it, style = Type.scaled(14), color = c.danger) }
        }
    }
}

/** Bar above the app while the daemon and the app cannot work together. */
@Composable
fun CompatibilityBar(title: String, message: String, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    Row(
        modifier.fillMaxWidth().background(c.popover).padding(horizontal = 16.dp, vertical = 10.dp).semantics(mergeDescendants = true) {},
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Symbol(Sym.UpdateMachine, 17, Modifier.padding(top = 2.dp), FixedColors.update)
        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(title, style = DataType.headline, color = c.fg)
            Text(message, style = DataType.subheadline, color = c.muted)
        }
    }
}

/** Notice in a page: a warning or a hint, with an optional title. */
@Composable
fun InlineNotice(text: String, modifier: Modifier = Modifier, warning: Boolean = false, title: String? = null) {
    val c = Fondation.colors
    val ink = if (warning) c.warning else c.muted
    Row(
        modifier.fillMaxWidth().background(c.overlay.copy(alpha = 0.04f), Shapes.banner).heightIn(min = 40.dp).padding(horizontal = 12.dp, vertical = 10.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically,
    ) {
        Symbol(if (warning) Sym.Warning else Sym.Info, 13, tint = ink)
        Column(Modifier.weight(1f)) {
            title?.let { Text(it, style = Type.scaled(13, FontWeight.SemiBold), color = c.fg) }
            Text(text, style = Type.scaled(13), color = c.muted)
        }
    }
}
