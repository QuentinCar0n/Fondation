package app.fondation.android.ui.data

import app.fondation.android.ui.theme.DataHue
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.Locale
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import uniffi.fondation_client_core.chartValueParts

class ChartMathTest {
    private val utc = ZoneId.of("UTC")
    private fun at(h: Int, m: Int = 0) = LocalDateTime.of(2026, 1, 1, h, m).atZone(utc).toInstant().toEpochMilli()

    @Test fun spansAreCutToTheWindow() {
        fun frame(a: Int, b: Int) = spanFrame(DaySpan(at(a), at(b), "x", DataHue.Blue), at(8), at(12))
        assertEquals(0f to 0.5f, frame(6, 10))
        assertEquals(0.75f to 0.25f, frame(11, 20))
        assertNull(frame(1, 8))
        assertNull(frame(12, 13))
    }

    @Test fun hoursOfTheTicks() {
        assertEquals(listOf(9, 12, 15), hourTicks(at(7, 30), at(16), 3, utc).map { it.hour })
        assertEquals(listOf(6), hourTicks(at(6), at(8), 3, utc).map { it.hour })
    }

    @Test fun aboutFourRoundValues() {
        assertEquals(listOf(0.0, 2500.0, 5000.0, 7500.0), niceTicks(0.0, 9000.0))
        assertEquals(emptyList(), niceTicks(3.0, 3.0))
    }

    @Test fun axisNumbersAreShort() {
        Locale.setDefault(Locale.US)
        assertEquals(listOf("0", "950", "1.2K", "250K", "3M"), listOf(0.0, 950.0, 1200.0, 250_000.0, 3e6).map(::compactNumber))
    }

    @Test fun valuesUseTheNumbersOfThePhone() {
        fun text(l: Locale, v: Double) = chartValueParts(v, 0u, null, chartLocale(l)).single().number
        assertEquals("8,412", text(Locale.US, 8412.0))
        assertEquals("8412", text(Locale.forLanguageTag("es-ES"), 8412.0))
        assertEquals("12,34,567", text(Locale.forLanguageTag("en-IN"), 1_234_567.0))
    }
}
