package app.fondation.android.ui.theme

import android.content.Context
import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.FiniteAnimationSpec
import androidx.compose.animation.core.LinearOutSlowInEasing
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.platform.LocalContext
import kotlin.math.PI
import kotlin.math.pow

private val EaseInOut = CubicBezierEasing(0.42f, 0f, 0.58f, 1f)

/** SwiftUI's `spring(duration:bounce:)`: the duration is the period of the undamped spring. */
private fun <T> bouncy(seconds: Double, bounce: Double): FiniteAnimationSpec<T> =
    spring(dampingRatio = (1 - bounce).toFloat(), stiffness = (2 * PI / seconds).pow(2).toFloat())

/**
 * The curves of the app (FMotion, DataMotion). No screen writes its own. Under reduced motion each
 * one is a short fade and nothing loops: ask [LocalMotion] rather than testing the setting.
 */
class Motion(val reduced: Boolean) {
    /** Toggles, content that appears, list insertions. */
    fun <T> snappy(): FiniteAnimationSpec<T> = pick { bouncy(0.28, 0.15) }
    /** Pills and size changes. */
    fun <T> spring(): FiniteAnimationSpec<T> = pick { bouncy(0.3, 0.12) }
    /** Success moments: a check, "Added". */
    fun <T> bounce(): FiniteAnimationSpec<T> = pick { bouncy(0.35, 0.3) }
    /** Panels and drawers. */
    fun <T> panel(): FiniteAnimationSpec<T> = pick { bouncy(0.32, 0.15) }
    /** One object that changes place across a page change. */
    fun <T> travel(): FiniteAnimationSpec<T> = pick { bouncy(0.34, 0.1) }
    /** Tab changes, and every curve under reduced motion. */
    fun <T> fade(): FiniteAnimationSpec<T> = tween(FADE_MS, easing = EaseInOut)
    /** A list that replaces its skeleton, the two lists of PR / Issues. */
    fun <T> swap(delayMs: Int = 0): FiniteAnimationSpec<T> = tween(FADE_MS, delayMs, LinearOutSlowInEasing)
    /** Rings and arcs that fill. */
    fun <T> fill(): FiniteAnimationSpec<T> = pick { spring(dampingRatio = 0.86f, stiffness = (2 * PI / 0.9).pow(2).toFloat()) }
    /** Numbers that count up. */
    fun <T> count(): FiniteAnimationSpec<T> = pick { tween(800, easing = LinearOutSlowInEasing) }

    private fun <T> pick(spec: () -> FiniteAnimationSpec<T>): FiniteAnimationSpec<T> = if (reduced) fade() else spec()

    companion object {
        const val FADE_MS = 180
        /** Between two cards that appear. */
        const val DATA_STAGGER_MS = 50
    }
}

val LocalMotion = staticCompositionLocalOf { Motion(reduced = false) }

private fun animationsOff(context: Context): Boolean =
    Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f

/** "Remove animations" of the system, followed while the app runs. */
@Composable
internal fun rememberMotion(): Motion {
    val context = LocalContext.current
    var reduced by remember { mutableStateOf(animationsOff(context)) }
    DisposableEffect(context) {
        val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) { reduced = animationsOff(context) }
        }
        context.contentResolver.registerContentObserver(
            Settings.Global.getUriFor(Settings.Global.ANIMATOR_DURATION_SCALE), false, observer,
        )
        onDispose { context.contentResolver.unregisterContentObserver(observer) }
    }
    return remember(reduced) { Motion(reduced) }
}
