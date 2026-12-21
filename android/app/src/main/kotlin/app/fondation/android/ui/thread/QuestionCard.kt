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
    sending: Boolean,
    onAnswer: (requestId: String, text: String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val requestId = item.requestId() ?: return
    val actionable = pending && !item.cached && !sending
    var text by rememberSaveable(requestId) { mutableStateOf("") }
    Card(modifier.fillMaxWidth()) {
        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(item.text, style = MaterialTheme.typography.bodyMedium)
            if (!pending) {
                Text("Answer sent", style = MaterialTheme.typography.labelMedium)
            } else {
                if (item.cached) {
                    Text("Waiting for your computer to confirm", style = MaterialTheme.typography.labelMedium)
                }
                if (sending) Text("Sending...", style = MaterialTheme.typography.labelMedium)
                OutlinedTextField(text, { text = it }, Modifier.fillMaxWidth(), enabled = actionable, label = { Text("Your answer") })
                Button(onClick = { onAnswer(requestId, text) }, enabled = actionable && text.isNotBlank()) { Text("Answer") }
            }
        }
    }
}
