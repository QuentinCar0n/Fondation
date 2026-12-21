package app.fondation.android.push

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import app.fondation.android.FondationApp
import app.fondation.android.MainActivity
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

const val CHANNEL_APPROVALS = "approvals"
const val CHANNEL_ACTIVITY = "activity"

/** Creates both notification channels; idempotent, called at app start. */
fun createNotificationChannels(context: Context) {
    val nm = context.getSystemService(NotificationManager::class.java)
    nm.createNotificationChannel(
        NotificationChannel(CHANNEL_APPROVALS, "Approvals and questions", NotificationManager.IMPORTANCE_HIGH),
    )
    nm.createNotificationChannel(
        NotificationChannel(CHANNEL_ACTIVITY, "Activity", NotificationManager.IMPORTANCE_DEFAULT),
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
        val threadId = message.data["thread_id"]
        val kind = message.data["kind"]
        val channel = if (kind == "approval" || kind == "question") CHANNEL_APPROVALS else CHANNEL_ACTIVITY
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) return
        createNotificationChannels(this)
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            threadId?.let { putExtra(MainActivity.EXTRA_THREAD_ID, it) }
        }
        val pending = PendingIntent.getActivity(
            this, (threadId ?: "").hashCode(), intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = NotificationCompat.Builder(this, channel)
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle(title)
            .setContentText(text)
            .setAutoCancel(true)
            .setContentIntent(pending)
            .build()
        getSystemService(NotificationManager::class.java)
            .notify((threadId ?: title).hashCode(), notification)
    }
}
