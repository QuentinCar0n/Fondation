package app.fondation.android.ui.approvals

import androidx.compose.runtime.Composable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.ui.graphics.Color
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.rgb

/** The tokens of the cards an agent asks with (`MThread` of the iPhone app). */
object RequestColors {
    private val dark: Boolean @Composable @ReadOnlyComposable get() = Fondation.colors.dark

    val card: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0x111111) else rgb(0xFCFCFC)
    val grouped: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0x1A1B1B) else rgb(0xF4F4F5)
    val border: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0x191919) else rgb(0xE4E4E7)
    val borderSubtle: Color @Composable @ReadOnlyComposable get() = border.copy(alpha = 0.7f)
    val fg: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0xF5F5F5) else rgb(0x27272A)
    val secondaryFg: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0x838383) else rgb(0x6F6F79)
    val tertiaryFg: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0x818181) else rgb(0x6F6F79)
    val primary: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0x346BF1) else rgb(0x1B4ED8)
    val primaryText: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0x4B7CF3) else rgb(0x1B4ED8)
    val secondary: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0x111111) else rgb(0xFAFAFA)
    val danger: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0x301214) else rgb(0xFCEBEC)
    val dangerFg: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0xFF6467) else rgb(0xC10007)
    val warningFg: Color @Composable @ReadOnlyComposable get() = if (dark) rgb(0xFFB900) else rgb(0xBB4D00)
}
