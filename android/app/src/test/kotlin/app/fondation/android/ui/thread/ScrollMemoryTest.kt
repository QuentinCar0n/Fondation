package app.fondation.android.ui.thread

import app.fondation.android.data.testSettings
import app.fondation.android.ui.thread.list.ScrollMemory
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import uniffi.fondation_client_core.ThreadScrollPosition

class ScrollMemoryTest {
    private val settings = testSettings()
    private var now = 1_000_000L
    private fun memory() = ScrollMemory(settings, CoroutineScope(Dispatchers.Default)) { now }
    private fun place(thread: String, atEnd: Boolean = false) = ThreadScrollPosition(thread, "http://studio", "row", "item", 4uL, 12.0, atEnd, now)

    @Test fun aPlaceComesBackOnlyAfterAnInterruption() {
        memory().apply { note(place("t1")); flush() }
        assertNull(memory().target("t1", "http://studio"), "a normal start opens at the end")
        val after = memory().apply { afterInterruption() }
        assertEquals("row", after.target("t1", "http://studio")?.rowId)
        after.done("t1")
        assertNull(after.target("t1", "http://studio"), "once")
    }

    @Test fun onlyTheFirstThreadOfTheRunTakesItsPlaceBack() {
        memory().apply { note(place("t1")); note(place("t2")); flush() }
        val after = memory().apply { afterInterruption() }
        assertEquals("row", after.target("t2", "http://studio")?.rowId)
        assertNull(after.target("t1", "http://studio"))
    }
}
