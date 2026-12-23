package app.fondation.android.data

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class SettingsStoreTest {
    @Test fun defaultsComeFromTheRegistryOfTheCore() {
        val s = testSettings()
        assertEquals("dark", s.text(SettingKeys.COLOR_SCHEME))
        assertTrue(s.bool(SettingKeys.HAPTICS))
        assertEquals(380, s.int(SettingKeys.INSPECTOR_WIDTH))
        assertEquals(16.0, s.double(SettingKeys.BASE_FONT_SIZE))
        assertEquals("", s.text(SettingKeys.HIDDEN_TABS))
        assertEquals("prs", s.text(SettingKeys.REVIEW_SECTION))
    }

    @Test fun aChangeMovesTheRevisionOnceAndIsKept() {
        val s = testSettings()
        val before = s.revision.value
        assertTrue(s.set(SettingKeys.HAPTICS, false))
        assertTrue(s.set(SettingKeys.HAPTICS, false))
        assertEquals(before + 1, s.revision.value)
        assertFalse(s.bool(SettingKeys.HAPTICS))
    }

    @Test fun aValueTheRegistryRefusesIsReportedNotSaved() {
        val s = testSettings()
        assertFalse(s.set(SettingKeys.COLOR_SCHEME, "pink"))
        assertFalse(s.set("not.a.key", true))
        assertEquals("dark", s.text(SettingKeys.COLOR_SCHEME))
    }
}
