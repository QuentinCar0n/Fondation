package app.fondation.android.ui.theme

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.testSettings
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import uniffi.fondation_client_core.colorContrast

class ThemeTokensTest {
    private fun hex(c: Color) = "%06X".format(c.toArgb() and 0xFFFFFF)
    private fun contrast(a: Color, b: Color) = colorContrast((a.toArgb() and 0xFFFFFF).toUInt(), (b.toArgb() and 0xFFFFFF).toUInt())

    @Test fun theDefaultThemeHasTheTokensOfTheTable() {
        val s = testSettings()
        val dark = themeTokens(s, dark = true).colors
        val light = themeTokens(s, dark = false).colors
        assertEquals(listOf("0A0A0A", "111111", "1A1B1B", "F5F5F5", "9E9E9E", "8A8A8A", "191919"), listOf(dark.screen, dark.card, dark.groupedCard, dark.fg, dark.muted, dark.tertiary, dark.border).map(::hex))
        assertEquals(listOf("FFFFFF", "FAFAFA", "F2F2F3", "0A0A0A", "5E5E5E", "6B6B6B", "E5E5E5"), listOf(light.screen, light.card, light.groupedCard, light.fg, light.muted, light.tertiary, light.border).map(::hex))
        assertEquals("8EA5FD" to "0E0E10", hex(dark.primary) to hex(dark.onPrimary))
        assertEquals("4353D6" to "FFFFFF", hex(light.primary) to hex(light.onPrimary))
        // mix(base, accent, 0.22) and mix(base, accent, 0.12).
        assertEquals("30354A" to "E8EAFA", hex(dark.primarySoft) to hex(light.primarySoft))
        assertEquals(listOf("000000", "050503", "282828", "0B0B0B", "1B1B1B", "121212"), dark.panel.let { listOf(it.canvas, it.sidebar, it.pill, it.composer, it.newComposerBorder, it.divide) }.map(::hex))
        assertEquals(0.1f, light.panel.hairline.alpha, 0.01f)
    }

    @Test fun mutedTextReadsOnEverySurface() {
        for (dark in listOf(true, false)) {
            val c = themeTokens(testSettings(), dark).colors
            for (surface in listOf(c.screen, c.card, c.groupedCard, c.chip, c.chipStrong)) assertTrue(contrast(c.muted, surface) >= 4.5, "dark=$dark ${hex(surface)}")
            for (surface in listOf(c.screen, c.card, c.groupedCard)) assertTrue(contrast(c.tertiary, surface) >= 4.5, "dark=$dark ${hex(surface)}")
        }
    }

    @Test fun theAccentFollowsThePalettesOfEachAppearance() {
        val s = testSettings()
        s.set("fondation.mobile.theme", "rose")
        s.set("fondation.mobile.themeDark", "tide")
        assertEquals("BE2357", hex(themeTokens(s, dark = false).colors.primary))
        val dark = themeTokens(s, dark = true)
        assertEquals("67C4F2", hex(dark.colors.primary))
        assertEquals("67C4F2", hex(dark.data.hue(DataHue.Accent).mark))
    }

    @Test fun aThemeReplacesItsTokensAndKeepsTheOthers() {
        val s = testSettings()
        s.set("fondation.theme", "claude")
        val claude = themeTokens(s, dark = true)
        assertEquals(listOf("262624", "30302E", "F0EEE6", "A6A39A", "D97757", "FFFFFF"), claude.colors.let { listOf(it.screen, it.groupedCard, it.fg, it.muted, it.primary, it.onPrimary) }.map(::hex))
        assertEquals("1F1F1F", hex(claude.colors.chip))
        assertTrue(claude.text.serifHeadings && !claude.text.monoStatus)
        s.set("fondation.theme.claudeSerif", false)
        assertTrue(!themeTokens(s, dark = true).text.serifHeadings)
        s.set("fondation.theme", "codex")
        val codex = themeTokens(s, dark = false)
        assertTrue(codex.text.monoStatus)
        assertEquals("0D0D0D" to "FFFFFF", hex(codex.colors.panel.sendFill) to hex(codex.colors.panel.sendGlyph))
        s.set("fondation.theme.codexAccent", true)
        assertEquals("10A37F", hex(themeTokens(s, dark = false).colors.primary))
    }

    @Test fun dataSurfacesAndHues() {
        val d = themeTokens(testSettings(), dark = false).data
        assertEquals(listOf("F2F2F7", "FFFFFF", "1C1C1E", "6C6C70"), listOf(d.page, d.card, d.primary, d.secondary).map(::hex))
        val orange = d.hue(DataHue.Orange)
        assertEquals("F26B1D" to "B34700", hex(orange.mark) to hex(orange.ink))
        assertEquals(0.12f, orange.wash.alpha, 0.01f)
        for (dark in listOf(true, false)) {
            val t = themeTokens(testSettings(), dark).data
            for (hue in DataHue.entries) assertTrue(contrast(t.hue(hue).ink, t.card) >= 4.5, "$hue dark=$dark")
        }
    }

    @Test fun textSettingsFollowTheirKeys() {
        val s = testSettings()
        assertEquals(TextSettings(), themeTokens(s, dark = true).text)
        s.set("fondation.mobile.font", "serif")
        s.set("fondation.mobile.codeCustomSize", true)
        s.set("fondation.mobile.renderMath", false)
        s.state.setSetting(SettingKeys.BASE_FONT_SIZE, uniffi.fondation_client_core.SettingValue.Double(20.0))
        val text = themeTokens(s, dark = true).text
        assertEquals("serif", text.design)
        assertEquals(13f, text.codeSize)
        assertEquals(false, text.renderMath)
        assertEquals(1.25f, text.replyScale)
    }
}
