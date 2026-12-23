package app.fondation.android.ui.thread

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.PanelCard
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticMoment
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import uniffi.fondation_client_core.TimelineItemView

/** Buttons are enabled only for a live pending request, never for one read from the cache. */
@Composable
fun ApprovalCard(
    item: TimelineItemView,
    pending: Boolean,
    sending: Boolean,
    onApprove: (requestId: String, approve: Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    val requestId = item.requestId() ?: return
    val actionable = pending && !item.cached && !sending
    val c = Fondation.colors
    val haptics = rememberHaptics()
    PanelCard(modifier) {
        Column(Modifier.fillMaxWidth().padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(item.text, style = Type.dynamic(15), color = c.fg)
            when {
                !pending -> Text("Answer sent", style = Type.scaled(12), color = c.muted)
                sending -> Text("Sending...", style = Type.scaled(12), color = c.muted)
                item.cached -> Text("Waiting for your computer to confirm", style = Type.scaled(12), color = c.muted)
            }
            if (pending) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    CapsuleButton("Allow", { haptics.play(HapticMoment.Approve); onApprove(requestId, true) }, size = 15, enabled = actionable, readable = true)
                    CapsuleButton("Deny", { haptics.play(HapticMoment.Decline); onApprove(requestId, false) }, kind = ButtonKind.Secondary, size = 15, enabled = actionable)
                }
            }
        }
    }
}
