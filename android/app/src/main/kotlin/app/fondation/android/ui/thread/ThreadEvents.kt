package app.fondation.android.ui.thread

import androidx.annotation.StringRes
import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import app.fondation.android.ui.theme.HapticMoment

/** A text of the resources, or one that comes from the machine or the core. */
sealed interface UiText {
    data class Res(@param:StringRes val id: Int, val args: List<Any> = emptyList()) : UiText
    data class Raw(val text: String) : UiText

    companion object {
        fun of(@StringRes id: Int, vararg args: Any): UiText = Res(id, args.toList())
    }
}

@Composable
fun UiText.text(): String = when (this) {
    is UiText.Res -> stringResource(id, *args.toTypedArray())
    is UiText.Raw -> text
}

fun UiText.text(context: android.content.Context): String = when (this) {
    is UiText.Res -> context.getString(id, *args.toTypedArray())
    is UiText.Raw -> text
}

/** An alert of the thread: what failed, why, and "Retry" when trying again can help. */
data class ThreadAlert(val title: UiText, val message: UiText? = null, val retry: (() -> Unit)? = null)

/** What the view model asks of the screen, once. */
sealed interface ThreadEvent {
    data class Done(val text: UiText) : ThreadEvent
    /** The fork takes the place of this thread. */
    data class Replace(val threadId: String) : ThreadEvent
    /** A side chat that just started: beside this thread on a tablet. */
    data class OpenThread(val threadId: String) : ThreadEvent
    data class Feel(val moment: HapticMoment) : ThreadEvent
    data object ScrollToEnd : ThreadEvent
    /** Shows the message, in the middle of the screen. */
    data class JumpTo(val itemId: String) : ThreadEvent
    /** The passage stands several times in its message: the user chooses. */
    data object ChooseQuote : ThreadEvent
    data object FocusComposer : ThreadEvent
    /** The thread was deleted. */
    data object Close : ThreadEvent
    /** The machine does not know the thread. */
    data object NotFound : ThreadEvent
}
