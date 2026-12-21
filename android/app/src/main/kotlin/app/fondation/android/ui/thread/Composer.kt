package app.fondation.android.ui.thread

import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp

@Composable
fun Composer(
    draft: String,
    sending: Boolean,
    running: Boolean,
    onDraft: (String) -> Unit,
    onSend: () -> Unit,
    onStop: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Row(modifier.fillMaxWidth().padding(8.dp), verticalAlignment = Alignment.CenterVertically) {
        OutlinedTextField(
            draft, onDraft,
            Modifier.weight(1f).padding(end = 8.dp),
            placeholder = { Text("Message") },
            maxLines = 5,
        )
        if (running) OutlinedButton(onClick = onStop) { Text("Stop") }
        else Button(onClick = onSend, enabled = draft.isNotBlank() && !sending) { Text("Envoyer") }
    }
}
