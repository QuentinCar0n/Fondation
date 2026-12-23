package app.fondation.android.push

import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Paint
import android.text.SpannableStringBuilder
import android.text.format.DateUtils
import android.text.style.ForegroundColorSpan
import android.text.style.TypefaceSpan
import androidx.core.app.NotificationCompat
import app.fondation.android.MainActivity
import app.fondation.android.R
import kotlin.math.max
import uniffi.fondation_client_core.ApprovalNotificationContent
import uniffi.fondation_client_core.AnswerResult
import uniffi.fondation_client_core.ApprovalScope
import uniffi.fondation_client_core.approvalContextLine
import uniffi.fondation_client_core.approvalRisk
import uniffi.fondation_client_core.approvalRiskLabel

/** An approval to announce: the notification, and the request its buttons answer. */
data class ApprovalAlert(
    val tag: String, val threadId: String, val title: String, val body: String, val atMs: Long,
    /** Null: the notification is tied to no request, its buttons say so and send nothing. */
    val requestId: String?, val hostId: String? = null, val noticeKey: String? = null, val content: ApprovalNotificationContent, val capture: Bitmap? = null,
) {
    val isBot: Boolean get() = content.botName != null
}

/** Draws the approvals and their results in the notifications of the phone. */
class ApprovalNotifications(private val context: Context) {
    private val manager = context.getSystemService(NotificationManager::class.java)

    fun ask(alert: ApprovalAlert) {
        createNotificationChannels(context)
        val b = NotificationCompat.Builder(context, CHANNEL_APPROVALS).setSmallIcon(R.drawable.ic_stat_fondation).setContentTitle(alert.title).setContentText(alert.body)
            .setSubText(context.getString(R.string.needs_your_ok)).setAutoCancel(true).setWhen(alert.atMs).setContentIntent(open(alert.threadId, alert.hostId)).setGroup(alert.threadId).setCategory(NotificationCompat.CATEGORY_MESSAGE)
        val picture = alert.capture?.let { ringed(it, alert.content.previewTarget) }
        if (picture != null) b.setStyle(NotificationCompat.BigPictureStyle().bigPicture(picture).setSummaryText(alert.body).also { it.setContentDescription(context.getString(R.string.capture_of_the_machine)) })
        else b.setStyle(NotificationCompat.BigTextStyle().bigText(details(alert)))
        val actions = if (alert.isBot) listOf(ApprovalScope.ONCE to R.string.allow, ApprovalScope.DECLINE to R.string.not_now)
        else listOf(ApprovalScope.ONCE to R.string.allow, ApprovalScope.SESSION to R.string.allow_for_session, ApprovalScope.DECLINE to R.string.not_now)
        actions.forEach { (scope, label) ->
            // The system asks to unlock the phone first.
            b.addAction(NotificationCompat.Action.Builder(0, context.getString(label), ApprovalActionReceiver.intent(context, alert, scope)).setAuthenticationRequired(true).setAllowGeneratedReplies(false).build())
        }
        manager.notify(alert.tag, 0, b.build())
    }

    /** The command, its risk in amber, then where it comes from. */
    private fun details(alert: ApprovalAlert): CharSequence = SpannableStringBuilder().apply {
        append(alert.body)
        alert.content.command?.let { command ->
            append("\n\n")
            append(command.lines().take(6).joinToString("\n"), TypefaceSpan("monospace"), 0)
            approvalRisk(command, null)?.let { append("\n\n"); append("⚠ " + approvalRiskLabel(it), ForegroundColorSpan(AMBER), 0) }
        }
        val age = System.currentTimeMillis() - alert.atMs
        append("\n\n")
        append(approvalContextLine(alert.content.source, alert.content.machine, age / 1000.0, DateUtils.getRelativeTimeSpanString(alert.atMs).toString()))
    }

    /** Takes the place of the notification that asked, without a sound. */
    fun result(r: AnswerResult) = quiet(r.notificationId, r.threadId, r.title, r.body, r.removeAfterMs?.toLong())

    fun quiet(tag: String, threadId: String, title: String, body: String, removeAfterMs: Long? = null) {
        createNotificationChannels(context)
        val b = NotificationCompat.Builder(context, CHANNEL_QUIET).setSmallIcon(R.drawable.ic_stat_fondation).setContentTitle(title).setContentText(body).setSilent(true).setAutoCancel(true)
            .setContentIntent(open(threadId, null)).setGroup(threadId)
        // The system removes it, even when the app is gone. A newer approval with this tag replaces it first.
        removeAfterMs?.let(b::setTimeoutAfter)
        manager.notify(tag, 0, b.build())
    }

    private fun open(threadId: String, hostId: String?) = PendingIntent.getActivity(
        context, threadId.hashCode(), Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra(MainActivity.EXTRA_THREAD_ID, threadId)
            hostId?.let { putExtra(MainActivity.EXTRA_HOST_ID, it) }
        }, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    companion object {
        private const val AMBER = 0xFFE0A030.toInt()

        fun decode(bytes: ByteArray): Bitmap? = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)

        /** The capture with a ring around what the bot is about to touch, in fractions of the picture. */
        fun ringed(source: Bitmap, target: List<Double>?): Bitmap {
            val t = target?.takeIf { it.size == 4 } ?: return source
            val out = source.copy(Bitmap.Config.ARGB_8888, true)
            val unit = max(1f, out.width / 360f)
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = 2 * unit; color = AMBER }
            val w = max((t[2] * out.width).toFloat(), 4 * unit)
            val h = max((t[3] * out.height).toFloat(), 4 * unit)
            val x = ((t[0] + t[2] / 2) * out.width).toFloat() - w / 2
            val y = ((t[1] + t[3] / 2) * out.height).toFloat() - h / 2
            Canvas(out).drawRoundRect(x, y, x + w, y + h, 3 * unit, 3 * unit, paint)
            return out
        }
    }
}
