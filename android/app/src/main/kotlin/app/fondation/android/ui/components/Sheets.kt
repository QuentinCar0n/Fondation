package app.fondation.android.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.background
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.BottomSheetDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import app.fondation.android.R
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.Fondation

/** How tall a sheet opens. */
enum class SheetSize {
    /** Half of the screen first, then the whole (iOS detents medium and large). */
    Medium,
    /** The whole height at once. */
    Large,
}

/**
 * Bottom sheet of the app, with the toast host of its window. Dragging it down, Back and a tap
 * outside close it.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun FondationSheet(onClose: () -> Unit, modifier: Modifier = Modifier, size: SheetSize = SheetSize.Large, content: @Composable ColumnScope.() -> Unit) {
    val c = Fondation.colors
    ModalBottomSheet(
        onDismissRequest = onClose, modifier = modifier,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = size == SheetSize.Large),
        containerColor = c.screen, contentColor = c.fg, tonalElevation = 0.dp,
        dragHandle = { BottomSheetDefaults.DragHandle(color = c.control) },
    ) {
        Box(if (size == SheetSize.Large) Modifier.fillMaxHeight() else Modifier) {
            Column(Modifier.fillMaxWidth(), content = content)
            Box(Modifier.matchParentSize()) { ToastHost() }
        }
    }
}

/** Header of a sheet: a title in the center, one button on each side. */
@Composable
fun SheetHeader(title: String, modifier: Modifier = Modifier, leading: @Composable () -> Unit = {}, trailing: @Composable () -> Unit = {}) {
    Box(modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 12.dp), Alignment.Center) {
        PageTitle(title, Modifier.padding(horizontal = 64.dp))
        Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween, Alignment.CenterVertically) {
            // Boxes: without a leading button, the trailing one stays at the end.
            Box { leading() }
            Box { trailing() }
        }
    }
}

/** Page over the whole window (full screen covers of the Apple app). Back closes it. */
@Composable
fun FullScreenCover(onClose: () -> Unit, content: @Composable () -> Unit) {
    Dialog(onClose, DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        Box(Modifier.fillMaxSize().background(Fondation.colors.screen)) {
            content()
            ToastHost()
        }
    }
}

data class AlertButton(val label: String, val destructive: Boolean = false, val run: () -> Unit = {})

/** Alert with its buttons in the order of the Apple one, the cancel button last on the left. */
@Composable
fun FondationAlert(title: String, message: String?, onDismiss: () -> Unit, buttons: List<AlertButton>, cancel: String? = null) {
    val c = Fondation.colors
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title, style = DataType.headline) },
        text = message?.let { { Text(it, style = DataType.subheadline, color = c.muted) } },
        containerColor = c.popover, titleContentColor = c.fg,
        confirmButton = {
            buttons.forEach { b ->
                TextButton(onClick = { onDismiss(); b.run() }) { Text(b.label, color = if (b.destructive) c.danger else c.primary) }
            }
        },
        dismissButton = cancel?.let { { TextButton(onClick = onDismiss) { Text(it, color = c.primary) } } },
    )
}

/** Alert that only tells something. */
@Composable
fun InfoAlert(title: String, message: String?, onDismiss: () -> Unit) =
    FondationAlert(title, message, onDismiss, listOf(AlertButton(stringResource(R.string.ok))))
