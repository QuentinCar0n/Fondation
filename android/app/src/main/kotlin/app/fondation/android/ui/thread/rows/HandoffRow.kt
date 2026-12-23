package app.fondation.android.ui.thread.rows

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.background
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rgb
import uniffi.fondation_client_core.TimelineHandoff
import uniffi.fondation_client_core.TimelineHandoffEndpoint
import uniffi.fondation_client_core.providerMarkInitials

/** The thread goes on with another account; the same account with another model is a quiet note. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun HandoffRow(handoff: TimelineHandoff) {
    val c = Fondation.colors
    if (handoff.isModelSwitch) {
        Text(handoff.note, Modifier.fillMaxWidth().padding(end = 4.dp).semantics { contentDescription = handoff.accessibilityLabel }, style = Type.scaled(12), color = c.muted, textAlign = TextAlign.End)
        return
    }
    var asked by remember { mutableStateOf<TimelineHandoffEndpoint?>(null) }
    Row(Modifier.fillMaxWidth().padding(horizontal = 2.dp, vertical = 4.dp).semantics { contentDescription = handoff.accessibilityLabel }, Arrangement.spacedBy(6.dp)) {
        Box(Modifier.size(24.dp), Alignment.Center) { Symbol(Sym.Handoff, 13, tint = c.tertiary) }
        FlowRow(Modifier.weight(1f), Arrangement.spacedBy(6.dp), Arrangement.spacedBy(2.dp), Alignment.CenterVertically) {
            Text(handoff.title, Modifier.padding(vertical = 3.dp), style = Type.scaled(14), color = c.muted)
            handoff.sources.forEachIndexed { i, e ->
                Row(Modifier.alpha(0.7f), Arrangement.spacedBy(2.dp), Alignment.CenterVertically) {
                    Endpoint(e) { asked = e }
                    if (i < handoff.sources.lastIndex) Text(",", style = Type.scaled(14), color = c.fg)
                }
            }
            Row(Modifier.alpha(0.7f), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
                if (handoff.sources.isNotEmpty()) Symbol(Sym.TrendFlat, 11, tint = c.muted)
                Endpoint(handoff.destination) { asked = handoff.destination }
            }
        }
    }
    asked?.let { InfoAlert(it.label, it.accountName) { asked = null } }
}

@Composable
private fun Endpoint(e: TimelineHandoffEndpoint, onAsk: () -> Unit) {
    val c = Fondation.colors
    val ink = e.color?.let { rgb(it) } ?: c.fg
    Row(Modifier.pressable(onAsk, label = stringResource(R.string.show_provider_account)).padding(vertical = 3.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
        ProviderMark(e, ink)
        Text(e.label, style = Type.scaled(14, FontWeight.Medium), color = ink, maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (e.showsAccount) Text(e.accountName, style = Type.scaled(14), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** First letter of the account until the settings area brings the logos of the providers. */
@Composable
private fun ProviderMark(e: TimelineHandoffEndpoint, ink: androidx.compose.ui.graphics.Color) {
    Box(Modifier.size(16.dp).background(ink.copy(alpha = if (e.showsBadge) 0.28f else 0.16f), RoundedCornerShape(4.dp)), Alignment.Center) {
        Text(providerMarkInitials(e.accountName).take(1), style = Type.scaled(9, FontWeight.Bold), color = ink, maxLines = 1)
    }
}
