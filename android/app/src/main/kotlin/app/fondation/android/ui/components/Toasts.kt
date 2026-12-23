package app.fondation.android.ui.components

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.SizeTransform
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.border
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.rememberHaptics
import kotlinx.coroutines.delay

data class ToastAction(val label: String, val run: () -> Unit)

enum class ToastKind { Success, Info, Failure }

data class Toast(
    val id: Long,
    val kind: ToastKind,
    val title: String,
    val message: String? = null,
    val action: ToastAction? = null,
    /** Called when it leaves without its action (time, close button, drag, another toast). */
    val onDismiss: () -> Unit = {},
) {
    val durationMs: Long
        get() = when (kind) {
            ToastKind.Success -> if (action == null) 2_000 else 5_000
            ToastKind.Info -> if (action == null) 3_000 else 5_000
            ToastKind.Failure -> 8_000
        }
}

/**
 * The one toast of the app. A new one replaces the one on screen. Each window (the app, a sheet)
 * holds a [ToastHost]; the window opened last draws the toast, so it is always above the rest.
 */
class ToastCenter {
    var current by mutableStateOf<Toast?>(null)
        private set
    private var nextId = 0L
    private val hosts = mutableStateListOf<Any>()

    fun success(title: String, action: ToastAction? = null) = show(ToastKind.Success, title, null, action)
    fun info(title: String, message: String? = null, action: ToastAction? = null) = show(ToastKind.Info, title, message, action)
    fun failure(title: String, message: String? = null, action: ToastAction? = null, onDismiss: () -> Unit = {}) =
        show(ToastKind.Failure, title, message, action, onDismiss)

    private fun show(kind: ToastKind, title: String, message: String?, action: ToastAction?, onDismiss: () -> Unit = {}) {
        val replaced = current
        current = Toast(++nextId, kind, title, message, action, onDismiss)
        replaced?.onDismiss?.invoke()
    }

    fun dismiss(id: Long) {
        val toast = current?.takeIf { it.id == id } ?: return
        current = null
        toast.onDismiss()
    }

    fun runAction(id: Long) {
        val action = current?.takeIf { it.id == id }?.action ?: return
        current = null
        action.run()
    }

    internal fun attach(host: Any) { hosts += host }
    internal fun detach(host: Any) { hosts -= host }
    internal fun drawsOn(host: Any): Boolean = hosts.lastOrNull() === host
}

val LocalToasts = staticCompositionLocalOf { ToastCenter() }

/** Copies a text and says "Copied" (or [confirmation]). */
@Composable
fun rememberCopy(confirmation: String = stringResource(R.string.copied)): (String) -> Unit {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val toasts = LocalToasts.current
    return remember(clipboard, toasts, confirmation) {
        { text -> clipboard.setText(AnnotatedString(text)); toasts.success(confirmation) }
    }
}

/**
 * Copy that reads the clipboard back: the toast when the text is there, else [onFailure], which
 * shows its own alert with a retry text.
 */
@Composable
fun rememberVerifiedCopy(onFailure: () -> Unit): (String) -> Boolean {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val toasts = LocalToasts.current
    val copied = stringResource(R.string.copied)
    return { text ->
        val ok = runCatching { clipboard.setText(AnnotatedString(text)) }.isSuccess && clipboard.getText()?.text == text
        if (ok) toasts.success(copied) else onFailure()
        ok
    }
}

/** Draws the toast 96 dp above the bottom edge: clear of the tab bar and the composer. */
@Composable
fun ToastHost(modifier: Modifier = Modifier) {
    val center = LocalToasts.current
    val host = remember { Any() }
    DisposableEffect(center) {
        center.attach(host)
        onDispose { center.detach(host) }
    }
    val toast = center.current.takeIf { center.drawsOn(host) }
    val haptics = rememberHaptics()
    LaunchedEffect(toast?.id) {
        toast ?: return@LaunchedEffect
        when (toast.kind) {
            ToastKind.Success -> haptics.play(HapticLevel.Success)
            ToastKind.Failure -> haptics.play(HapticLevel.Error)
            ToastKind.Info -> {}
        }
        delay(toast.durationMs)
        center.dismiss(toast.id)
    }
    val motion = LocalMotion.current
    Box(modifier.fillMaxSize().navigationBarsPadding(), Alignment.BottomCenter) {
        AnimatedContent(
            toast, Modifier.padding(bottom = 96.dp, start = 16.dp, end = 16.dp),
            contentKey = { it?.id }, contentAlignment = Alignment.Center, label = "toast",
            transitionSpec = {
                val enter = if (motion.reduced) fadeIn(motion.fade()) else fadeIn(motion.fade()) + slideInVertically(motion.spring()) { it }
                enter togetherWith fadeOut(motion.fade()) using SizeTransform(clip = false)
            },
        ) { shown ->
            if (shown != null) {
                ToastView(shown, onAction = { haptics.play(HapticLevel.Tap); center.runAction(shown.id) }, onClose = { center.dismiss(shown.id) })
            }
        }
    }
}

@Composable
fun ToastView(toast: Toast, onAction: () -> Unit, onClose: () -> Unit, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    val (symbol, tint) = when (toast.kind) {
        ToastKind.Success -> Sym.CheckCircle to c.primary
        ToastKind.Info -> Sym.Info to c.muted
        ToastKind.Failure -> Sym.Warning to c.danger
    }
    val closes = toast.action == null && toast.kind == ToastKind.Failure
    Row(
        modifier
            .widthIn(max = 560.dp)
            .pointerInput(toast.id) {
                var dragged = 0f
                detectVerticalDragGestures(onDragStart = { dragged = 0f }, onDragEnd = { if (dragged > 20.dp.toPx()) onClose() }) { _, dy -> dragged += dy }
            }
            .semantics { liveRegion = if (toast.kind == ToastKind.Failure) LiveRegionMode.Assertive else LiveRegionMode.Polite }
            .floating(Shapes.toast, 18.dp, 0.25f)
            .background(c.popover, Shapes.toast)
            .border(1.dp, c.overlay.copy(alpha = 0.08f), Shapes.toast)
            .heightIn(min = 48.dp)
            .padding(start = 16.dp, end = if (toast.action == null && !closes) 16.dp else 8.dp, top = if (toast.message == null) 4.dp else 10.dp, bottom = if (toast.message == null) 4.dp else 10.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = if (toast.message == null) Alignment.CenterVertically else Alignment.Top,
    ) {
        Symbol(symbol, 16, tint = tint)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(toast.title, style = DataType.cardTitle, color = c.fg)
            toast.message?.let { Text(it, style = DataType.caption, color = c.muted) }
        }
        toast.action?.let { LinkButton(it.label, onAction, Modifier.padding(horizontal = 8.dp), size = 15, weight = FontWeight.SemiBold) }
        if (closes) SymbolButton(Sym.Close, stringResource(R.string.dismiss), onClose, size = 12, box = 44, tint = c.muted)
    }
}
