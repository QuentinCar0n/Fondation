package app.fondation.android.ui.thread

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import uniffi.fondation_client_core.TimelineItemView

@Composable
fun QuestionCard(
    item: TimelineItemView,
    pending: Boolean,
    onAnswer: (requestId: String, text: String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val requestId = item.requestId() ?: return
    val actionable = pending && !item.cached
    var text by rememberSaveable(requestId) { mutableStateOf("") }
    Card(modifier.fillMaxWidth()) {
        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(item.text, style = MaterialTheme.typography.bodyMedium)
            if (!pending) {
                Text("Réponse envoyée", style = MaterialTheme.typography.labelMedium)
            } else {
                if (item.cached) {
                    Text("En attente de confirmation de ton ordinateur", style = MaterialTheme.typography.labelMedium)
                }
                OutlinedTextField(text, { text = it }, Modifier.fillMaxWidth(), enabled = actionable, label = { Text("Ta réponse") })
                Button(onClick = { onAnswer(requestId, text) }, enabled = actionable && text.isNotBlank()) { Text("Répondre") }
            }
        }
    }
}
