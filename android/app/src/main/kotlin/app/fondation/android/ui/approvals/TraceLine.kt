package app.fondation.android.ui.approvals

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.rows.foldLine
import app.fondation.android.ui.thread.rows.symbolOf
import uniffi.fondation_client_core.ApprovalOutcome

/** An answered approval: "Allowed for this session · git push". A tap opens what was asked. */
@Composable
fun TraceLine(outcome: ApprovalOutcome, action: String, detail: String?, modifier: Modifier = Modifier) {
    val muted = Fondation.colors.panel.fgMuted
    var open by rememberSaveable { mutableStateOf(false) }
    Column(modifier.fillMaxWidth(), Arrangement.spacedBy(4.dp)) {
        Row(
            Modifier.testTag("fd.approval.decision").fillMaxWidth().then(if (detail != null) Modifier.foldLine(open) { open = !open }.heightIn(min = 44.dp) else Modifier.semantics(mergeDescendants = true) {})
                .padding(vertical = 4.dp),
            Arrangement.spacedBy(4.dp), Alignment.CenterVertically,
        ) {
            Box(Modifier.size(15.dp), Alignment.Center) { Symbol(symbolOf(outcome.symbol, Sym.Check), 11, tint = muted) }
            // One text: a narrow screen cuts the action, never the outcome.
            Text(if (action.isBlank()) outcome.word else "${outcome.word} · $action", Modifier.weight(1f, fill = false), style = Type.scaled(13), color = muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (detail != null) Symbol(if (open) Sym.ExpandUp else Sym.ExpandDown, 10, tint = muted)
        }
        if (open && detail != null) CommandBox(detail)
    }
}
