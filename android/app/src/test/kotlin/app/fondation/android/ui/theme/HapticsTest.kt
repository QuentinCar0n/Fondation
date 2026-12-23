package app.fondation.android.ui.theme

import kotlin.test.Test
import kotlin.test.assertEquals

class HapticsTest {
    @Test fun oneSwitchGatesEveryLevel() {
        var on = true
        val played = mutableListOf<HapticLevel>()
        val haptics = Haptics({ on }, { played += it })
        haptics.play(HapticMoment.Send)
        haptics.play(HapticLevel.Tap)
        on = false
        HapticLevel.entries.forEach(haptics::play)
        assertEquals(listOf(HapticLevel.Confirm, HapticLevel.Tap), played)
    }

    @Test fun momentsHaveTheLevelsOfTheIPhone() {
        assertEquals(
            listOf("Confirm", "Confirm", "Confirm", "Success", "Success", "Warning", "Error", "Select"),
            HapticMoment.entries.map { it.level.name },
        )
        for (no in listOf("deny", "Decline", "REJECT", "cancel")) assertEquals(HapticMoment.Decline, HapticMoment.ofApproval(no))
        for (yes in listOf("allow", "once", "session")) assertEquals(HapticMoment.Approve, HapticMoment.ofApproval(yes))
    }

    @Test fun eachLevelIsADifferentVibration() {
        for (sdk in listOf(31, 36)) assertEquals(HapticLevel.entries.size, HapticLevel.entries.map { feedbackConstant(it, sdk) }.toSet().size)
    }
}
