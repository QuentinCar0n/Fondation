package app.fondation.android.ui.thread

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.FormField
import app.fondation.android.ui.components.PanelCard
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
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
    val c = Fondation.colors
    PanelCard(modifier) {
        Column(Modifier.fillMaxWidth().padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(item.text, style = Type.dynamic(15), color = c.fg)
            if (!pending) {
                Text("Answer sent", style = Type.scaled(12), color = c.muted)
            } else {
                if (item.cached) Text("Waiting for your computer to confirm", style = Type.scaled(12), color = c.muted)
                if (sending) Text("Sending...", style = Type.scaled(12), color = c.muted)
                FormField(text, { text = it }, "Your answer", enabled = actionable, singleLine = false)
                CapsuleButton("Answer", { onAnswer(requestId, text) }, size = 15, enabled = actionable && text.isNotBlank(), readable = true)
            }
        }
    }
}
