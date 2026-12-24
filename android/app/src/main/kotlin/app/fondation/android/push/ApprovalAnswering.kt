package app.fondation.android.push

import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import app.fondation.android.FondationApp
import app.fondation.android.R
import app.fondation.android.data.AnswerQueue
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.objects
import app.fondation.android.data.parseObject
import app.fondation.android.data.string
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import uniffi.fondation_client_core.AnswerResult
import uniffi.fondation_client_core.ApprovalScope
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.DeviceState
import uniffi.fondation_client_core.NotificationAnswer
import uniffi.fondation_client_core.approvalScope

/**
 * The answers given from the notifications. The core keeps them on the disk and knows when to try
 * again; this wakes it: when the machine is back, at the time of the next try, and from a job of
 * the system when the app is gone.
 */
class ApprovalAnswering(
    private val repo: FondationRepository, private val state: suspend () -> DeviceState, private val scope: CoroutineScope, private val show: (AnswerResult) -> Unit, private val keepAwake: (Boolean) -> Unit,
) {
    private val lock = Mutex()
    private var queue: AnswerQueue? = null
    private var timer: Job? = null

    private suspend fun queue(): AnswerQueue = lock.withLock { queue ?: state().let { s -> repo.call { answers(s) }.getOrThrow() }.also { queue = it } }

    fun start() = scope.launch { repo.connection.collect { if (it == ConnectionState.ONLINE) flush(allDue = true) } }

    /** Kept before the first try. It goes on when the one who asked stops waiting for it. */
    fun answer(answer: NotificationAnswer): Job = scope.launch {
        val q = queue()
        keepAwake(true)
        q.answer(repo.currentMachine().orEmpty(), answer)?.let(show)
        again(q)
    }

    suspend fun flush(allDue: Boolean): Boolean {
        val q = queue()
        if (!q.isEmpty) { q.flush(repo.currentMachine().orEmpty(), allDue).forEach(show); again(q) }
        return q.isEmpty
    }

    private fun again(q: AnswerQueue) {
        timer?.cancel()
        keepAwake(!q.isEmpty)
        val at = q.nextAttemptAtMs ?: return
        timer = scope.launch { delay((at - System.currentTimeMillis()).coerceAtLeast(500)); flush(allDue = false) }
    }
}

/** A tap on a button of an approval. */
class ApprovalActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val graph = (context.applicationContext as FondationApp).graph
        val thread = intent.getStringExtra(THREAD) ?: return
        val tag = intent.getStringExtra(TAG) ?: return
        // A word this app does not know approves nothing, and the notification says so.
        val choice = approvalScope(intent.getStringExtra(CHOICE).orEmpty()) ?: run {
            graph.approvalNotifications.quiet(tag, thread, context.getString(R.string.open_to_answer), context.getString(R.string.answer_not_known))
            return
        }
        val isBot = intent.getBooleanExtra(BOT, false)
        val request = intent.getStringExtra(REQUEST)
        if (request == null) {
            graph.approvalNotifications.quiet(tag, thread, context.getString(R.string.open_to_answer), context.getString(R.string.tied_to_no_request, context.getString(if (isBot) R.string.word_card else R.string.word_request)))
            return
        }
        val pending = goAsync()
        CoroutineScope(SupervisorJob() + Dispatchers.Default).launch {
            try {
                // The system leaves a receiver about ten seconds; the job takes over after that.
                withTimeoutOrNull(9_000) {
                    graph.approvalAnswering.answer(NotificationAnswer(thread, request, choice, isBot, tag, intent.getStringExtra(KEY), intent.getStringExtra(SUMMARY).orEmpty(), intent.getStringExtra(MACHINE)?.ifBlank { null } ?: "your computer")).join()
                }
            } finally { pending.finish() }
        }
    }

    companion object {
        private const val CHOICE = "choice"; private const val THREAD = "thread"; private const val REQUEST = "request"; private const val TAG = "tag"; private const val BOT = "bot"
        private const val KEY = "key"; private const val SUMMARY = "summary"; private const val MACHINE = "machine"

        fun intent(context: Context, alert: ApprovalAlert, scope: ApprovalScope): PendingIntent {
            val word = when (scope) { ApprovalScope.ONCE -> "once"; ApprovalScope.SESSION -> "session"; ApprovalScope.DECLINE -> "decline" }
            val intent = Intent(context, ApprovalActionReceiver::class.java).setAction("$word:${alert.tag}").putExtra(CHOICE, word).putExtra(THREAD, alert.threadId).putExtra(REQUEST, alert.requestId).putExtra(TAG, alert.tag)
                .putExtra(BOT, alert.isBot).putExtra(KEY, alert.noticeKey).putExtra(MACHINE, alert.content.machine)
                .putExtra(SUMMARY, uniffi.fondation_client_core.approvalShortSummary(alert.content.command, alert.body.ifBlank { alert.title }))
            return PendingIntent.getBroadcast(context, "$word|${alert.tag}|${alert.requestId}".hashCode(), intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        }
    }
}

/** Sends the answers that wait once the phone has a network, even when the app was closed. */
class ApprovalAnswerJob : JobService() {
    private var work: Job? = null
    override fun onStartJob(params: JobParameters): Boolean {
        val graph = (applicationContext as FondationApp).graph
        work = CoroutineScope(SupervisorJob() + Dispatchers.Default).launch {
            val done = withTimeoutOrNull(60_000) { graph.approvalAnswering.flush(allDue = true) } ?: false
            jobFinished(params, !done)
        }
        return true
    }
    override fun onStopJob(params: JobParameters): Boolean { work?.cancel(); return true }

    companion object {
        private const val ID = 4100
        fun schedule(context: Context, on: Boolean) {
            val jobs = context.getSystemService(JobScheduler::class.java)
            if (!on) { jobs.cancel(ID); return }
            if (jobs.getPendingJob(ID) != null) return
            jobs.schedule(JobInfo.Builder(ID, ComponentName(context, ApprovalAnswerJob::class.java)).setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY).setMinimumLatency(30_000).setBackoffCriteria(30_000, JobInfo.BACKOFF_POLICY_EXPONENTIAL).build())
        }
    }
}

/** The open approval a notice speaks of: the one it names, else the newest of its thread. Null when the machine does not say. */
suspend fun openApproval(api: DaemonApi, threadId: String, named: String?): JsonObject? {
    val page = withTimeoutOrNull(6_000) { api.get("/api/threads/$threadId").getOrNull() }?.takeIf { it.ok } ?: return null
    return parseObject(page.body)?.objects("items").orEmpty().mapNotNull { it["kind"] as? JsonObject }
        .filter { it.string("type") == "approval_request" && it.string("request_id") != null && (it["decision"] == null || it["decision"] == kotlinx.serialization.json.JsonNull) }
        .let { open -> if (named != null) open.firstOrNull { it.string("request_id") == named } else open.lastOrNull() }
}

/** `approval:<id>` and `card:<id>`: the request a push names. */
fun requestOf(occurrence: String?): String? = occurrence?.let { it.removePrefix("approval:").takeIf { r -> r != it } ?: it.removePrefix("card:").takeIf { r -> r != it } }?.ifBlank { null }
