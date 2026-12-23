package app.fondation.android.ui.components

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ToastCenterTest {
    @Test fun timesOfTheKinds() {
        val action = ToastAction("Undo") {}
        fun ms(kind: ToastKind, a: ToastAction? = null) = Toast(1, kind, "x", action = a).durationMs
        assertEquals(listOf(2_000L, 5_000L), listOf(ms(ToastKind.Success), ms(ToastKind.Success, action)))
        assertEquals(listOf(3_000L, 5_000L), listOf(ms(ToastKind.Info), ms(ToastKind.Info, action)))
        assertEquals(8_000L, ms(ToastKind.Failure, action))
    }

    @Test fun aNewToastReplacesTheOneOnScreen() {
        val c = ToastCenter()
        var left = 0
        c.failure("one", onDismiss = { left++ })
        val first = c.current!!.id
        c.success("two")
        assertEquals("two" to 1, c.current?.title to left)
        // The timer of the first one cannot take the second away.
        c.dismiss(first)
        assertEquals("two", c.current?.title)
    }

    @Test fun theActionRunsOnceAndIsNotADismissal() {
        val c = ToastCenter()
        var ran = 0
        var left = 0
        c.failure("x", action = ToastAction("Try again") { ran++ }, onDismiss = { left++ })
        val id = c.current!!.id
        c.runAction(id)
        c.runAction(id)
        assertEquals(1 to 0, ran to left)
        assertNull(c.current)
    }

    @Test fun theWindowOpenedLastDrawsTheToast() {
        val c = ToastCenter()
        val app = Any()
        val sheet = Any()
        c.attach(app)
        assertTrue(c.drawsOn(app))
        c.attach(sheet)
        assertTrue(c.drawsOn(sheet) && !c.drawsOn(app))
        c.detach(sheet)
        assertTrue(c.drawsOn(app))
    }

    @Test fun rowsRevealOnlyAfterASkeletonAndForHalfASecond() {
        var now = 0L
        val gate = RevealGate { now }
        assertFalse(gate.wantsReveal(0))
        gate.skeletonShown()
        assertTrue(gate.wantsReveal(0) && gate.wantsReveal(11))
        assertFalse(gate.wantsReveal(12))
        gate.revealStarted()
        now = 499_000_000
        assertTrue(gate.wantsReveal(3))
        now = 500_000_000
        assertFalse(gate.wantsReveal(3))
    }
}
