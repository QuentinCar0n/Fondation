package app.fondation.android.ui.approvals

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.isTraversalGroup
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.answeredForm

/** A form once settled: each question with its answer, or that it was skipped or closed. */
@Composable
internal fun AnsweredFormCard(kindJson: String) {
    val c = Fondation.colors.panel
    val form = remember(kindJson) { answeredForm(kindJson) } ?: return
    val label = stringResource(R.string.questions)
    Column(
        Modifier.fillMaxWidth().background(c.pill.copy(alpha = c.pill.alpha * 0.55f), RoundedCornerShape(16.dp)).semantics { isTraversalGroup = true; contentDescription = label }.padding(14.dp),
        Arrangement.spacedBy(10.dp),
    ) {
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            Symbol(if (form.outcome == null) Sym.BubbleCheck else Sym.Bubble, 13, tint = c.fgMuted)
            Text(form.header, style = Type.dynamic(13, FontWeight.SemiBold), color = c.fgMuted)
        }
        form.questions.forEach { q ->
            Row(Modifier.semantics(mergeDescendants = true) {}, Arrangement.spacedBy(8.dp)) {
                if (q.header.isNotEmpty()) HeaderChip(q.header)
                Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                    Text(q.question, style = Type.dynamic(15), color = c.fgMuted)
                    q.answer?.let { SelectionContainer { Text(it, style = Type.dynamic(16, FontWeight.SemiBold), color = c.fg) } }
                }
            }
        }
        form.chatAnswer?.let { Text(it, style = Type.dynamic(16), color = c.fg) }
    }
}
