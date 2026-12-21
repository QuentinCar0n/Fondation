package app.fondation.android.ui.thread

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import uniffi.fondation_client_core.TimelineItemView

/** Buttons are enabled only for a live pending request, never for one read from the cache. */
@Composable
fun ApprovalCard(
    item: TimelineItemView,
    pending: Boolean,
    onApprove: (requestId: String, approve: Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    val requestId = item.requestId() ?: return
    val actionable = pending && !item.cached
    Card(modifier.fillMaxWidth()) {
        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(item.text, style = MaterialTheme.typography.bodyMedium)
            when {
                !pending -> Text("Réponse envoyée", style = MaterialTheme.typography.labelMedium)
                item.cached -> Text("En attente de confirmation de ton ordinateur", style = MaterialTheme.typography.labelMedium)
            }
            if (pending) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(onClick = { onApprove(requestId, true) }, enabled = actionable) { Text("Autoriser") }
                    OutlinedButton(onClick = { onApprove(requestId, false) }, enabled = actionable) { Text("Refuser") }
                }
            }
        }
    }
}
