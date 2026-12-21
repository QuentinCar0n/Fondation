package app.fondation.android.ui.thread

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.mikepenz.markdown.m3.Markdown
import uniffi.fondation_client_core.TimelineItemView
import uniffi.fondation_client_core.TimelineKind

private const val CURSOR = "\u258C"

/** Wave 1 rendering: paragraphs, code and lists through the Markdown library. */
@Composable
fun TimelineRow(
    item: TimelineItemView,
    sending: Boolean,
    onApprove: (requestId: String, approve: Boolean) -> Unit,
    onAnswer: (requestId: String, text: String) -> Unit,
    modifier: Modifier = Modifier,
) {
    when (val kind = item.kind) {
        TimelineKind.User -> Box(modifier.fillMaxWidth(), contentAlignment = Alignment.CenterEnd) {
            Surface(shape = RoundedCornerShape(20.dp), color = MaterialTheme.colorScheme.primaryContainer) {
                Text(item.text, Modifier.padding(horizontal = 14.dp, vertical = 10.dp))
            }
        }
        TimelineKind.Assistant -> Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            // The cursor is appended to the text so it follows the last line.
            Markdown(if (item.streaming) item.text + CURSOR else item.text)
        }
        TimelineKind.Tool -> Surface(modifier.fillMaxWidth(), shape = RoundedCornerShape(12.dp), color = MaterialTheme.colorScheme.surfaceContainerHigh) {
            Text(item.text, Modifier.padding(10.dp), style = MaterialTheme.typography.bodySmall)
        }
        is TimelineKind.Approval -> ApprovalCard(item, kind.pending, sending, onApprove, modifier)
        is TimelineKind.Question -> QuestionCard(item, kind.pending, sending, onAnswer, modifier)
        TimelineKind.Other -> Text(item.text, modifier, style = MaterialTheme.typography.bodySmall)
    }
}
