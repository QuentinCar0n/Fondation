package app.fondation.android.ui.theme

import android.os.Build
import android.view.HapticFeedbackConstants
import android.view.View
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalView
import app.fondation.android.data.LocalSettings
import app.fondation.android.data.SettingKeys

enum class HapticLevel { Tap, Select, Confirm, Success, Warning, Error }

/** What just happened, and how it feels (`HapticMoment`). */
enum class HapticMoment(val level: HapticLevel) {
    Send(HapticLevel.Confirm), Stop(HapticLevel.Confirm), Swipe(HapticLevel.Confirm),
    Approve(HapticLevel.Success), TurnDone(HapticLevel.Success),
    Decline(HapticLevel.Warning), Failure(HapticLevel.Error),
    /** A tab, a segment, another computer. */
    SwitchChoice(HapticLevel.Select);

    companion object {
        /** The answer given to an approval. */
        fun ofApproval(mode: String): HapticMoment =
            if (mode.lowercase() in setOf("deny", "decline", "reject", "cancel")) Decline else Approve
    }
}

/** The one way the app vibrates: the switch "Haptics" of Settings > General gates it all. */
class Haptics(private val enabled: () -> Boolean, private val perform: (HapticLevel) -> Unit) {
    fun play(level: HapticLevel) { if (enabled()) perform(level) }
    fun play(moment: HapticMoment) = play(moment.level)
}

internal fun feedbackConstant(level: HapticLevel, sdk: Int = Build.VERSION.SDK_INT): Int = when (level) {
    HapticLevel.Tap -> HapticFeedbackConstants.VIRTUAL_KEY
    HapticLevel.Select ->
        if (sdk >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) HapticFeedbackConstants.SEGMENT_TICK else HapticFeedbackConstants.CLOCK_TICK
    HapticLevel.Confirm -> HapticFeedbackConstants.CONTEXT_CLICK
    HapticLevel.Success -> HapticFeedbackConstants.CONFIRM
    HapticLevel.Warning -> HapticFeedbackConstants.LONG_PRESS
    HapticLevel.Error -> HapticFeedbackConstants.REJECT
}

@Composable
fun rememberHaptics(): Haptics {
    val view: View = LocalView.current
    val settings = LocalSettings.current
    return remember(view, settings) {
        Haptics({ settings.bool(SettingKeys.HAPTICS) }) { view.performHapticFeedback(feedbackConstant(it)) }
    }
}
