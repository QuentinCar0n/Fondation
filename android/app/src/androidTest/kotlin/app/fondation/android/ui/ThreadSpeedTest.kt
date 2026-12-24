package app.fondation.android.ui

import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import android.view.FrameMetrics
import android.view.Window
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Text
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import app.fondation.android.data.FakeThread
import app.fondation.android.data.SampleThreads
import app.fondation.android.support.ShellHost
import app.fondation.android.ui.registry.AreaRegistry
import app.fondation.android.ui.shell.AppRoot
import app.fondation.android.ui.theme.FondationTheme
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.serialization.json.put
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.fondation_client_core.ClientEvent

/**
 * How a thread of 5000 items opens and scrolls, with the real clock of the screen and no test rule
 * in the way. The figures go to the log (tag ThreadSpeed): an emulator draws with the processor, so
 * and other work of
 * the host slows it: read the processor time of the main thread, and compare with the plain list.
 */
@RunWith(AndroidJUnit4::class)
class ThreadSpeedTest {
    private class Frame(val ui: Double, val total: Double, val first: Boolean)

    private val frames = CopyOnWriteArrayList<Frame>()
    /** Processor time of the main thread from one frame to the next, in ms: what the app itself costs. */
    private val cpu = CopyOnWriteArrayList<Double>()
    private var last = 0L
    private val beat = object : android.view.Choreographer.FrameCallback {
        override fun doFrame(now: Long) {
            val used = android.os.Debug.threadCpuTimeNanos()
            if (last > 0 && used - last > 300_000) cpu += (used - last) / 1e6
            last = used
            android.view.Choreographer.getInstance().postFrameCallback(this)
        }
    }

    private val ui get() = InstrumentationRegistry.getInstrumentation().uiAutomation
    private fun shell(command: String) = android.os.ParcelFileDescriptor.AutoCloseInputStream(ui.executeShellCommand(command)).use { it.readBytes() }

    private fun clear() { frames.clear(); cpu.clear() }

    private fun report(name: String) {
        // The first frame of a window is its creation.
        val all = frames.filter { !it.first }
        if (all.isEmpty()) { Log.i(TAG, "$name: no frame"); return }
        val main = all.map { it.ui }.sorted()
        val total = all.map { it.total }.sorted()
        fun at(l: List<Double>, p: Int) = "%.1f".format(l[(l.size * p / 100).coerceAtMost(l.lastIndex)])
        Log.i(TAG, "$name: ${all.size} frames, main thread ms p50 ${at(main, 50)} p90 ${at(main, 90)} p99 ${at(main, 99)} max ${at(main, 100)}, over 16.7 ms ${main.count { it > 16.7 }}; whole frame p50 ${at(total, 50)} p90 ${at(total, 90)} p99 ${at(total, 99)}")
        val used = cpu.sorted()
        if (used.isNotEmpty()) Log.i(TAG, "$name: processor time of the main thread per frame ms p50 ${at(used, 50)} p90 ${at(used, 90)} p99 ${at(used, 99)} max ${at(used, 100)}, over 16.7 ms ${used.count { it > 16.7 }} of ${used.size}")
        clear()
    }

    private fun listen(a: ComponentActivity, worker: HandlerThread) {
        android.view.Choreographer.getInstance().postFrameCallback(beat)
        a.window.addOnFrameMetricsAvailableListener(Window.OnFrameMetricsAvailableListener { _, m, _ ->
            fun ms(id: Int) = m.getMetric(id) / 1e6
            val main = ms(FrameMetrics.INPUT_HANDLING_DURATION) + ms(FrameMetrics.ANIMATION_DURATION) + ms(FrameMetrics.LAYOUT_MEASURE_DURATION) + ms(FrameMetrics.DRAW_DURATION)
            frames += Frame(main, ms(FrameMetrics.TOTAL_DURATION), m.getMetric(FrameMetrics.FIRST_DRAW_FRAME) == 1L)
        }, Handler(worker.looper))
    }

    private fun <T> onThread(thread: FakeThread, block: (ShellHost, ActivityScenario<ComponentActivity>) -> T): T {
        val h = ShellHost(SampleThreads.client(thread))
        val worker = HandlerThread("frames").apply { start() }
        return ActivityScenario.launch(ComponentActivity::class.java).use { scenario ->
            scenario.onActivity { a ->
                a.enableEdgeToEdge()
                listen(a, worker)
                a.setContent { FondationTheme(h.settings, true) { AppRoot(h.viewModel, h.graph, h.settings, remember { AreaRegistry(allAreas) }, null) {} } }
            }
            SystemClock.sleep(3_000)
            block(h, scenario).also { worker.quitSafely() }
        }
    }

    /** The same gestures on the simplest list there is: what this screen can do at best. */
    @Test fun aPlainListForComparison() {
        val worker = HandlerThread("frames").apply { start() }
        ActivityScenario.launch(ComponentActivity::class.java).use { scenario ->
            scenario.onActivity { a ->
                a.enableEdgeToEdge()
                listen(a, worker)
                a.setContent {
                    LazyColumn(Modifier.fillMaxSize(), rememberLazyListState(4_990)) { items(5_000) { Text("Row number $it, a short text and nothing more", Modifier.padding(16.dp)) } }
                }
            }
            SystemClock.sleep(3_000)
            clear()
            flings("plain list")
        }
        worker.quitSafely()
    }

    private fun flings(name: String) {
        val (w, height) = size()
        repeat(12) { shell("input swipe ${w * 2 / 3} ${height * 3 / 10} ${w * 2 / 3} ${height * 7 / 10} 90"); SystemClock.sleep(900) }
        report("$name, fling up x12")
        repeat(12) { shell("input swipe ${w * 2 / 3} ${height * 7 / 10} ${w * 2 / 3} ${height * 3 / 10} 90"); SystemClock.sleep(900) }
        report("$name, fling down x12")
    }

    private fun size() = shell("wm size").decodeToString().trim().substringAfterLast(' ').split("x").map { it.toInt() }

    @Test fun aThreadOf5000ItemsOpensAndScrolls() {
        val thread = SampleThreads.long(1_667)
        onThread(thread) { h, scenario ->
            clear()
            val start = SystemClock.uptimeMillis()
            scenario.onActivity { h.shell.openThread("long") }
            val end = start + 60_000
            var ready = 0L
            while (ready == 0L && SystemClock.uptimeMillis() < end) {
                SystemClock.sleep(10)
                if (shows("Answer number 1666")) ready = SystemClock.uptimeMillis()
            }
            assertTrue("the end of the thread is on screen", ready > 0)
            Log.i(TAG, "open: end of the thread readable after at most ${ready - start} ms")
            SystemClock.sleep(1_500)
            report("open")
            flings("thread")
        }
    }

    @Test fun aReplyBeingWrittenIsCheapUnderALongThread() {
        val thread = SampleThreads.long(1_667)
        val head = "The answer:"
        thread.put(app.fondation.android.data.FakeItem("live", 9_000, "run1", System.currentTimeMillis(), "assistant_message") { put("text", head); put("streaming", true) })
        thread.view = thread.view.copy(status = "running", runId = "run1", runStartedAtMs = System.currentTimeMillis())
        onThread(thread) { h, scenario ->
            scenario.onActivity { h.shell.openThread("long") }
            SystemClock.sleep(3_000)
            clear()
            var bytes = head.length.toLong()
            repeat(300) { n ->
                val more = if (n % 25 == 24) "\n\nAnother paragraph, number $n." else " word$n"
                thread.append("live", bytes, more)
                bytes += more.length
                h.observer.onEvent(ClientEvent.TimelineDelta("long"))
                SystemClock.sleep(20)
            }
            SystemClock.sleep(500)
            assertTrue(shows("number 299"))
            report("streaming 300 pieces, 50 a second")
        }
    }

    private fun shows(text: String): Boolean {
        fun find(n: android.view.accessibility.AccessibilityNodeInfo?): Boolean =
            n != null && (n.text?.contains(text) == true || (0 until n.childCount).any { find(n.getChild(it)) })
        return find(ui.rootInActiveWindow)
    }

    private companion object { const val TAG = "ThreadSpeed" }
}
