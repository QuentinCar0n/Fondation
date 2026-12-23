package app.fondation.android.ui.theme

import androidx.compose.runtime.Immutable
import androidx.compose.ui.graphics.Color
import uniffi.fondation_client_core.ThemeColors
import uniffi.fondation_client_core.ThemePalette
import uniffi.fondation_client_core.colorMix
import uniffi.fondation_client_core.themePalette

/** 0xRRGGBB of the core and of the token tables. */
fun rgb(value: UInt, alpha: Float = 1f): Color = Color(0xFF000000L or value.toLong()).copy(alpha = alpha)
fun rgb(value: Long, alpha: Float = 1f): Color = Color(0xFF000000L or value).copy(alpha = alpha)

/**
 * The tokens of the phone and tablet screens (`MStyle` of the Apple app). Use these names in the
 * screens, never a hex value and never a role of the Material color scheme.
 */
@Immutable
data class FondationColors(
    val dark: Boolean,
    /** Background of a screen. */
    val screen: Color,
    val card: Color,
    /** Card of a grouped list. */
    val groupedCard: Color,
    val fg: Color,
    /** Secondary text. */
    val muted: Color,
    /** Faint strokes and fills, never text. */
    val mutedDecor: Color,
    /** Counts and times. */
    val tertiary: Color,
    val border: Color,
    val borderSubtle: Color,
    val chevron: Color,
    /** The accent: buttons, switches, links, selection, badges. */
    val primary: Color,
    /** Text or glyph on [primary]. */
    val onPrimary: Color,
    /** Fill tinted with the accent: selection, active chips. */
    val primarySoft: Color,
    /** Faint fill or stroke over a surface: always with an alpha. */
    val overlay: Color,
    /** Text on a fill of [fg]. */
    val inverseFg: Color,
    val chip: Color,
    val chipStrong: Color,
    /** Stroke of a control, disabled send button. */
    val control: Color,
    /** Command palette, menus. */
    val popover: Color,
    val dangerSoft: Color,
    /** Text of the working state. */
    val sky: Color,
    val emerald: Color,
    val indigo: Color,
    val warning: Color,
    val danger: Color,
    /** Tokens shared with the Mac: panels, timeline, composer. */
    val panel: PanelColors,
) {
    /** The highlight of the open row of a sidebar. */
    val selection: Color get() = primary.copy(alpha = 0.18f)
}

/** The tokens of the shared components (`FStyle` of FondationKit). */
@Immutable
data class PanelColors(
    val canvas: Color,
    val sidebar: Color,
    val border: Color,
    val divider: Color,
    val selectedRow: Color,
    val pill: Color,
    val composer: Color,
    val composerBorder: Color,
    val newComposerBorder: Color,
    val card: Color,
    val cardBorder: Color,
    /** Bubble of the user's messages. */
    val bubble: Color,
    val code: Color,
    val text: Color,
    val textStrong: Color,
    val textMuted: Color,
    val textDim: Color,
    val fg: Color,
    val fgMuted: Color,
    val field: Color,
    val hairline: Color,
    val divide: Color,
    val accentSoft: Color,
    val onAccent: Color,
    val focusRing: Color,
    val sendFill: Color,
    val sendGlyph: Color,
) {
    val fieldBorder: Color get() = border
    val controlFg: Color get() = fg.copy(alpha = 0.8f)
}

/** The same in both appearances and in every theme. */
object FixedColors {
    val surfaceDark = rgb(0x0C0C0C)
    val cardDivider = rgb(0x1C1C1C)
    val claude = rgb(0xD97757)
    val working = rgb(0x7186D0)
    val done = rgb(0x7DCA96)
    val added = rgb(0x7DCA96)
    val removed = rgb(0xE5646B)
    val stop = rgb(0xD9453F)
    /** Count badge of the bell: white reads at 7.4:1 on it. */
    val badge = rgb(0xB00010)
    val editor = rgb(0x3B9DED)
    /** Orange of the system on iOS: the update bar. */
    val update = rgb(0xFF9500)
}

/** The tokens for the theme and the accent the core gives, in one appearance. */
fun fondationColors(core: ThemeColors, dark: Boolean): FondationColors {
    val theme: ThemePalette? = core.palette
    fun pick(light: Long, darkValue: Long) = rgb(if (dark) darkValue else light)
    fun themed(value: UInt?, light: Long, darkValue: Long, alpha: Float = 1f) =
        value?.let { rgb(it, alpha) } ?: rgb(if (dark) darkValue else light, alpha)
    return FondationColors(
        dark = dark,
        screen = themed(theme?.canvas, 0xFFFFFF, 0x0A0A0A),
        card = themed(theme?.cardBg, 0xFAFAFA, 0x111111),
        groupedCard = themed(theme?.groupedCard, 0xF2F2F3, 0x1A1B1B),
        fg = themed(theme?.fg, 0x0A0A0A, 0xF5F5F5),
        muted = themed(theme?.fgMuted, 0x5E5E5E, 0x9E9E9E),
        mutedDecor = themed(theme?.fgMuted, 0x6E6E6E, 0x838383),
        tertiary = themed(theme?.textDim, 0x6B6B6B, 0x8A8A8A),
        border = themed(theme?.divider, 0xE5E5E5, 0x191919),
        borderSubtle = themed(theme?.divider, 0xE5E5E5, 0x191919, 0.7f),
        chevron = themed(theme?.fgMuted, 0x6E6E6E, 0x818181, 0.42f),
        primary = rgb(core.accent),
        onPrimary = rgb(theme?.onAccent ?: core.onAccent),
        primarySoft = rgb(core.accentSoft),
        overlay = pick(0x000000, 0xFFFFFF),
        inverseFg = pick(0xFFFFFF, 0x0A0A0A),
        chip = pick(0xEEEEEF, 0x1F1F1F),
        chipStrong = pick(0xE4E4E6, 0x2A2A2A),
        control = pick(0xD4D4D8, 0x3A3A3A),
        popover = pick(0xFFFFFF, 0x161616),
        dangerSoft = pick(0xFDE8E8, 0x301214),
        sky = pick(0x006DAE, 0x00BCFF),
        emerald = pick(0x007A55, 0x5EE9B5),
        indigo = pick(0x4F39F6, 0xA3B3FF),
        warning = pick(0x9C5B00, 0xFFB900),
        danger = pick(0xE7000B, 0xFF6467),
        panel = panelColors(core, dark),
    )
}

private fun panelColors(core: ThemeColors, dark: Boolean): PanelColors {
    // Without a theme, the shared components take the default palette the core holds.
    val p = core.palette ?: themePalette("fondation", dark, mobile = false, codexGreen = false)
    fun pick(light: Long, darkValue: Long) = rgb(if (dark) darkValue else light)
    return PanelColors(
        canvas = rgb(p.canvas),
        sidebar = rgb(p.sidebar),
        border = rgb(p.border),
        divider = rgb(p.divider),
        selectedRow = rgb(core.selectedRow),
        pill = rgb(p.pill),
        composer = rgb(p.composerBg),
        composerBorder = rgb(p.composerBorder),
        newComposerBorder = if (core.palette == null) pick(0xE5E5E5, 0x1B1B1B) else rgb(p.composerBorder),
        card = rgb(p.cardBg),
        cardBorder = rgb(p.cardBorder),
        bubble = rgb(core.bubble),
        code = rgb(p.codeBg),
        text = rgb(p.text),
        textStrong = rgb(p.textStrong),
        textMuted = rgb(p.textMuted),
        textDim = rgb(p.textDim),
        fg = rgb(p.fg),
        fgMuted = rgb(p.fgMuted),
        field = if (core.palette == null) pick(0xFFFFFF, 0x161617) else rgb(p.composerBg),
        hairline = rgb(p.hairline, p.hairlineAlpha.toFloat()),
        divide = rgb(p.panelDivider),
        accentSoft = rgb(core.accentSoft),
        onAccent = rgb(core.onAccent),
        focusRing = rgb(core.accent, core.focusRingAlpha.toFloat()),
        sendFill = rgb(core.sendFill),
        sendGlyph = rgb(core.sendGlyph),
    )
}

/** Mix of two token colors, as the core does it (per channel, rounded to 8 bits). */
fun mix(a: Long, b: UInt, t: Double): Color = rgb(colorMix(a.toUInt(), b, t))
