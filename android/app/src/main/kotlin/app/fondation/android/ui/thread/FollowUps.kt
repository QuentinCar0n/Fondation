package app.fondation.android.ui.thread

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.setValue
import app.fondation.android.R
import app.fondation.android.data.DaemonApi
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.FollowUpLabel
import uniffi.fondation_client_core.FollowUpLabels
import uniffi.fondation_client_core.followUpRecord
import uniffi.fondation_client_core.followUpSwitchFailure

/** What the machine decided of the messages sent while a turn runs: steered, or queued. */
class FollowUps(private val threadId: String, private val api: DaemonApi, private val scope: CoroutineScope, private val alert: (ThreadAlert) -> Unit) {
    private val labels = FollowUpLabels()
    /** Grows with each change, so that the markers follow. */
    private var version by mutableIntStateOf(0)

    fun load() {
        if (!labels.shouldLoad(threadId)) return
        scope.launch { api.get("/api/threads/$threadId/followups").getOrNull()?.takeIf { it.status == 200 }?.let { labels.set(threadId, it.body); version++ } }
    }

    fun steer(text: String): FollowUpLabel? { version; return labels.steer(threadId, text) }

    /** "Also run after this turn": a copy of the message waits in the queue. */
    fun alsoQueue(messageId: String) = scope.launch {
        val answer = api.post("/api/threads/$threadId/followups/$messageId/switch").getOrNull()
        val failure = followUpSwitchFailure((answer?.status ?: 0).toUShort(), answer?.body.orEmpty())
        if (failure != null) alert(ThreadAlert(UiText.of(R.string.switch_message_failed), UiText.Raw(failure)))
        else answer?.body?.let(::followUpRecord)?.let { labels.upsert(threadId, it); version++ }
    }
}
