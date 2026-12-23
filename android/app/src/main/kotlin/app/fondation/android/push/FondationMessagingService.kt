package app.fondation.android.push

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import app.fondation.android.AppGraph
import app.fondation.android.FondationApp
import app.fondation.android.data.string
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull
import uniffi.fondation_client_core.ApprovalNotificationContent
import uniffi.fondation_client_core.BytesOptions
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.isBotCard
import app.fondation.android.MainActivity
import app.fondation.android.R
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

const val CHANNEL_APPROVALS = "approvals"
const val CHANNEL_ACTIVITY = "activity"
/** Quiet hours: the account service sends silent alerts on this channel (no sound). */
const val CHANNEL_QUIET = "quiet"

/** Creates both notification channels; idempotent, called at app start. */
fun createNotificationChannels(context: Context) {
    val nm = context.getSystemService(NotificationManager::class.java)
    nm.createNotificationChannel(
        NotificationChannel(CHANNEL_APPROVALS, "Approvals and questions", NotificationManager.IMPORTANCE_HIGH),
    )
    nm.createNotificationChannel(
        NotificationChannel(CHANNEL_ACTIVITY, "Activity", NotificationManager.IMPORTANCE_DEFAULT),
    )
    nm.createNotificationChannel(
        NotificationChannel(CHANNEL_QUIET, "During quiet hours", NotificationManager.IMPORTANCE_LOW),
    )
}

class FondationMessagingService : FirebaseMessagingService() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    override fun onNewToken(token: String) {
        val graph = (applicationContext as FondationApp).graph
        scope.launch { graph.pushRegistrar.onNewToken(token) }
    }

    /** Foreground only: in background the system shows the notification block itself. */
    override fun onMessageReceived(message: RemoteMessage) {
        val title = message.notification?.title ?: return
        val text = message.notification?.body.orEmpty()
        val kind = message.data["kind"]
        val hostId = message.data["host_id"]
        val graph = (applicationContext as FondationApp).graph
        // A push from another machine than the attached one would open its thread id here: open the app only.
        val connectMachine = graph.repository.attachedConnectMachine()
        val threadId = message.data["thread_id"].takeIf { hostId == null || connectMachine == null || hostId == connectMachine }
        val channel = when {
            message.data["silent"] == "1" -> CHANNEL_QUIET
            kind == "approval" || kind == "question" -> CHANNEL_APPROVALS
            else -> CHANNEL_ACTIVITY
        }
        if (!NotificationManagerCompat.from(this).areNotificationsEnabled()) return
        createNotificationChannels(this)
        if (kind == "approval" && threadId != null) {
            scope.launch { askApproval(graph, message, threadId, title, text) }
            return
        }
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            threadId?.let { putExtra(MainActivity.EXTRA_THREAD_ID, it) }
            hostId?.let { putExtra(MainActivity.EXTRA_HOST_ID, it) }
        }
        val pending = PendingIntent.getActivity(
            this, (threadId ?: "").hashCode(), intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = NotificationCompat.Builder(this, channel)
            .setSmallIcon(R.drawable.ic_stat_fondation)
            .setContentTitle(title)
            .setContentText(text)
            .setAutoCancel(true)
            .setContentIntent(pending)
            .build()
        // Tagged by the notice key with id 0, like the form the system shows from the push
        // (android.notification.tag; keys over 64 characters are hashed by the service, so those
        // only replace each other here): a repeat replaces the earlier notification.
        val tag = message.data["notice_key"]
        getSystemService(NotificationManager::class.java)
            .notify(tag, if (tag != null) 0 else (threadId ?: title).hashCode(), notification)
    }

    /** With its buttons, tied to the request it speaks of, and what is asked. */
    private suspend fun askApproval(graph: AppGraph, message: RemoteMessage, threadId: String, title: String, text: String) {
        val key = message.data["notice_key"]
        val named = requestOf(message.data["occurrence"])
        val item = openApproval(graph.daemon, threadId, named)
        val shell = graph.repository.shell.value
        val project = shell?.activeThreads?.firstOrNull { it.id == threadId }?.projectId
        val preview = item?.string("preview_path")?.takeIf { isBotCard(it) }
        val bot = item?.string("bot_name") ?: if (preview != null) "Bot" else null
        val target = (item?.get("preview_target") as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.doubleOrNull }
        val capture = preview?.let { path -> withTimeoutOrNull(8_000) { graph.repository.call { requestBytes(RequestMethod.GET, path, emptyList(), null, BytesOptions(anyStatus = true), null) }.getOrNull() } }?.takeIf { it.status.toInt() == 200 }?.data?.let(ApprovalNotifications::decode)
        graph.approvalNotifications.ask(
            ApprovalAlert(
                key ?: "approval:$threadId", threadId, title, text, message.sentTime.takeIf { it > 0 } ?: System.currentTimeMillis(), named ?: item?.string("request_id"), message.data["host_id"], key,
                ApprovalNotificationContent(item?.string("command")?.take(600) ?: item?.string("title"), bot ?: shell?.projects?.firstOrNull { it.id == project }?.name, shell?.environmentName?.ifBlank { null }, bot, null, target), capture,
            ),
        )
    }
}
