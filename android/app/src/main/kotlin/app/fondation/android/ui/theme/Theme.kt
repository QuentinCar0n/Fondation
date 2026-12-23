package app.fondation.android.ui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import app.fondation.android.data.LocalSettings
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.SettingsStore
import app.fondation.android.data.rememberSetting
import uniffi.fondation_client_core.ColorSchemeChoice
import uniffi.fondation_client_core.SettingPlatform
import uniffi.fondation_client_core.mobileColorScheme
import uniffi.fondation_client_core.mobileReplyScale
import uniffi.fondation_client_core.mobileReplyStyle
import uniffi.fondation_client_core.themeColors
import uniffi.fondation_client_core.themeSettings

/** Everything the theme settings of the core decide for one appearance. */
@Immutable
data class ThemeTokens(val colors: FondationColors, val data: DataColors, val text: TextSettings)

fun themeTokens(settings: SettingsStore, dark: Boolean): ThemeTokens {
    val core = themeColors(settings.state, SettingPlatform.MOBILE, dark)
    val theme = themeSettings(settings.state)
    val reply = mobileReplyStyle(settings.state)
    return ThemeTokens(
        colors = fondationColors(core, dark),
        data = dataColors(core, dark),
        text = TextSettings(
            design = reply.design,
            codeSize = reply.codeSize?.toFloat(),
            renderMath = reply.renderMath,
            replyScale = mobileReplyScale(settings.double(SettingKeys.BASE_FONT_SIZE)).toFloat(),
            serifHeadings = theme.theme == "claude" && theme.claudeSerif,
            monoStatus = theme.theme == "codex",
        ),
    )
}

private val LocalColors = staticCompositionLocalOf<FondationColors> { error("no FondationTheme") }
private val LocalDataColors = staticCompositionLocalOf<DataColors> { error("no FondationTheme") }

object Fondation {
    val colors: FondationColors @Composable @ReadOnlyComposable get() = LocalColors.current
    val data: DataColors @Composable @ReadOnlyComposable get() = LocalDataColors.current
}

/** The Color scheme setting: dark by default, whatever the system says. */
@Composable
private fun resolveDark(choice: ColorSchemeChoice): Boolean = when (choice) {
    ColorSchemeChoice.LIGHT -> false
    ColorSchemeChoice.DARK -> true
    ColorSchemeChoice.SYSTEM -> isSystemInDarkTheme()
}

/**
 * Theme of the whole app, from the settings of the phone. It follows each change of the settings.
 * [dark] forces an appearance (previews and screenshots).
 */
@Composable
fun FondationTheme(settings: SettingsStore, dark: Boolean? = null, content: @Composable () -> Unit) {
    CompositionLocalProvider(LocalSettings provides settings) {
        val isDark = dark ?: resolveDark(rememberSetting { mobileColorScheme(text(SettingKeys.COLOR_SCHEME)) })
        val tokens = rememberSetting(isDark) { themeTokens(this, isDark) }
        val scheme = remember(tokens.colors) { materialScheme(tokens.colors) }
        CompositionLocalProvider(
            LocalColors provides tokens.colors,
            LocalDataColors provides tokens.data,
            LocalTextSettings provides tokens.text,
            LocalMotion provides rememberMotion(),
            LocalContentColor provides tokens.colors.fg,
        ) {
            MaterialTheme(colorScheme = scheme, typography = materialTypography(), content = content)
        }
    }
}

/** [rememberSetting] for a value that also depends on [key]. */
@Composable
private fun <T> rememberSetting(key: Any, read: SettingsStore.() -> T): T =
    androidx.compose.runtime.key(key) { rememberSetting(read) }

/** The Material 3 controls carry the Fondation tokens through this mapping. */
private fun materialScheme(c: FondationColors): ColorScheme {
    val base = if (c.dark) darkColorScheme() else lightColorScheme()
    return base.copy(
        primary = c.primary, onPrimary = c.onPrimary, primaryContainer = c.primarySoft, onPrimaryContainer = c.fg,
        inversePrimary = c.primary,
        secondary = c.fg, onSecondary = c.inverseFg, secondaryContainer = c.primarySoft, onSecondaryContainer = c.fg,
        tertiary = c.indigo, onTertiary = c.inverseFg, tertiaryContainer = c.chip, onTertiaryContainer = c.fg,
        background = c.screen, onBackground = c.fg,
        surface = c.screen, onSurface = c.fg, surfaceVariant = c.chip, onSurfaceVariant = c.muted, surfaceTint = c.primary,
        surfaceBright = c.popover, surfaceDim = c.screen,
        surfaceContainerLowest = c.screen, surfaceContainerLow = c.popover, surfaceContainer = c.popover,
        surfaceContainerHigh = c.popover, surfaceContainerHighest = c.chipStrong,
        inverseSurface = c.fg, inverseOnSurface = c.inverseFg,
        error = c.danger, onError = c.inverseFg, errorContainer = c.dangerSoft, onErrorContainer = c.danger,
        outline = c.control, outlineVariant = c.border,
    )
}

@Composable
private fun materialTypography(): Typography {
    val base = Typography()
    return base.copy(
        headlineSmall = Type.dynamic(20, androidx.compose.ui.text.font.FontWeight.SemiBold),
        titleMedium = Type.dynamic(17, androidx.compose.ui.text.font.FontWeight.SemiBold),
        bodyLarge = Type.dynamic(17),
        bodyMedium = Type.dynamic(15),
        bodySmall = Type.dynamic(13),
        labelLarge = Type.dynamic(15, androidx.compose.ui.text.font.FontWeight.SemiBold),
        labelMedium = Type.dynamic(12, androidx.compose.ui.text.font.FontWeight.Medium),
    )
}
