package app.fondation.android.ui.thread.list

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import app.fondation.android.data.SettingsStore
import app.fondation.android.ui.thread.feed.ThreadKeys
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.SettingValue
import uniffi.fondation_client_core.ThreadScrollPosition
import uniffi.fondation_client_core.ThreadScrollPositions

/**
 * Where the reader was in each thread, so that a thread reopens there after a crash or after the
 * system took the app out of memory. A normal opening starts at the end. The rules, the limit of 60
 * threads and the format are in the core.
 */
class ScrollMemory(private val settings: SettingsStore, private val scope: CoroutineScope, private val now: () -> Long = System::currentTimeMillis) {
    private val positions = ThreadScrollPositions((settings.state.setting(ThreadKeys.SCROLL_POSITIONS) as? SettingValue.Json)?.value)
    /** The end of the last run, until the first thread of this one is on screen. */
    private val interrupted = AtomicReference(false)

    /** This run follows one that did not end well: the first thread opened takes its place back. */
    fun afterInterruption() { interrupted.set(true) }

    /** The saved place, only for the thread a launch reopens. */
    fun target(threadId: String, machine: String): ThreadScrollPosition? {
        if (interrupted.getAndSet(false) == true) positions.arm(threadId, now())
        return positions.restoreTarget(threadId, machine, now())
    }

    fun note(position: ThreadScrollPosition) {
        if (positions.note(position, now())) scope.launch(Dispatchers.IO) { delay(500); flush() }
    }

    fun done(threadId: String) = positions.finishRestore(threadId)

    fun flush() {
        positions.flush()?.let { json -> settings.save("the reading places") { settings.state.setSetting(ThreadKeys.SCROLL_POSITIONS, SettingValue.Json(json)) } }
    }

    companion object {
        /** How the last process of the app ended, as the system tells it. */
        fun wasInterrupted(context: Context): Boolean {
            val manager = context.getSystemService(ActivityManager::class.java) ?: return false
            val last = runCatching { manager.getHistoricalProcessExitReasons(context.packageName, 0, 1).firstOrNull() }.getOrNull() ?: return false
            return when (last.reason) {
                ApplicationExitInfo.REASON_CRASH, ApplicationExitInfo.REASON_CRASH_NATIVE, ApplicationExitInfo.REASON_ANR,
                ApplicationExitInfo.REASON_LOW_MEMORY, ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE, ApplicationExitInfo.REASON_SIGNALED,
                -> true
                else -> false
            }
        }
    }
}
