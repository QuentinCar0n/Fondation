package app.fondation.android.ui.approvals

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
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.isTraversalGroup
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.Tone
import app.fondation.android.ui.components.color
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.rows.symbolOf
import uniffi.fondation_client_core.ApprovalRisk
import uniffi.fondation_client_core.ApprovalSubject
import uniffi.fondation_client_core.ApprovalSummary
import uniffi.fondation_client_core.ApprovalVerb
import uniffi.fondation_client_core.approvalRiskLabel

/** What an approval card says. The words come from the core. */
data class ApprovalCardContent(
    val subject: ApprovalSubject,
    val summary: ApprovalSummary,
    /** Name of the card for TalkBack: "Needs your OK: Run a command". */
    val label: String,
    val source: String? = null,
    val command: String? = null,
    val details: List<String> = emptyList(),
    /** App of "Always allow", on the card of a bot. */
    val appName: String? = null,
    /** The endpoint takes a note with a decline. */
    val allowsNote: Boolean = true,
    val notice: String? = null,
    val footnote: String? = null,
    val enabled: Boolean = true,
)

/**
 * The one approval card: a thread, a bot and a sub-agent ask with it. Solid, one hairline. The only
 * amber is the risk line and the ring of the capture.
 */
@Composable
fun ApprovalCardView(
    content: ApprovalCardContent, onAnswer: (ApprovalVerb, String?) -> Unit, modifier: Modifier = Modifier, requestId: String? = null,
    face: (@Composable () -> Unit)? = null, capture: (@Composable () -> Unit)? = null,
) {
    val c = Fondation.colors
    val shape = RoundedCornerShape(20.dp)
    Column(
        modifier.testTag("fd.approval.card").fillMaxWidth().clip(shape).background(if (c.dark) c.groupedCard else c.screen).border(Dimens.hairline, c.panel.hairline, shape)
            .semantics { isTraversalGroup = true; contentDescription = content.label; requestId?.let { stateDescription = it } }.padding(16.dp),
        Arrangement.spacedBy(12.dp),
    ) {
        Header(content, face)
        content.command?.let { CommandBox(it) }
        content.summary.risk?.let { RiskLine(it) }
        if (content.details.isNotEmpty()) SelectionContainer {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) { content.details.forEach { Text(it, style = Type.dynamic(13), color = c.panel.fgMuted) } }
        }
        capture?.let { Box(Modifier.clip(RoundedCornerShape(12.dp))) { it() } }
        content.notice?.let { Text(it, style = Type.dynamic(13), color = c.panel.fgMuted) }
        ApprovalButtons(content.subject, content.appName, content.allowsNote, content.enabled, onAnswer, Modifier.padding(top = 2.dp))
        content.footnote?.let { Text(it, style = Type.dynamic(13), color = c.panel.fgMuted) }
    }
}

@Composable
private fun Header(content: ApprovalCardContent, face: (@Composable () -> Unit)?) {
    val c = Fondation.colors
    val summary = content.summary
    Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(10.dp)) {
        Box(Modifier.size(28.dp).clearAndSetSemantics {}) {
            if (face != null) face()
            else Box(Modifier.size(28.dp).background(c.overlay.copy(alpha = if (c.dark) 0.08f else 0.05f), RoundedCornerShape(8.dp)), Alignment.Center) {
                Symbol(symbolOf(summary.symbol, Sym.Tools), 13, tint = c.panel.fgMuted)
            }
        }
        Column(Modifier.weight(1f).heightIn(min = 28.dp), Arrangement.spacedBy(2.dp, Alignment.CenterVertically)) {
            Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
                Text(summary.headline, Modifier.weight(1f), style = Type.dynamic(15, FontWeight.SemiBold), color = c.panel.fg)
                content.source?.let { Text(it, Modifier.widthIn(max = 140.dp), style = Type.dynamic(13), color = c.panel.fgMuted, maxLines = 1, overflow = TextOverflow.Ellipsis) }
            }
            summary.subtitle?.let { SelectionContainer { Text(it, style = Type.dynamic(13), color = c.panel.fgMuted, maxLines = 6, overflow = TextOverflow.Ellipsis) } }
        }
    }
}

@Composable
private fun RiskLine(risk: ApprovalRisk) {
    val label = approvalRiskLabel(risk)
    val warning = stringResource(R.string.approval_warning, label)
    Row(Modifier.clearAndSetSemantics { contentDescription = warning }, Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
        Symbol(Sym.WarningFilled, 11, tint = Tone.NeedsYou.color())
        Text(label, style = Type.dynamic(13, FontWeight.Medium), color = Tone.NeedsYou.color())
    }
}
