package app.fondation.android.ui.chats

import android.content.Context
import android.text.format.DateFormat
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import java.time.Instant
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.format.TextStyle
import java.util.Date
import java.util.Locale
import uniffi.fondation_client_core.snoozePresets

/** An entry of a menu. With [sub] it opens a second page in place of the menu. */
class MenuItem(
    val label: String, val symbol: Sym? = null, val detail: String? = null, val destructive: Boolean = false, val enabled: Boolean = true,
    val sub: List<MenuItem>? = null, val run: () -> Unit = {},
)

/** Menu whose pages take the place of one another: Android has no menu inside a menu. */
@Composable
fun PagedMenu(open: Boolean, onClose: () -> Unit, items: () -> List<MenuItem>) {
    if (!open) return
    val c = Fondation.colors
    val root = remember { items() }
    var path by remember { mutableStateOf(listOf<MenuItem>()) }
    DropdownMenu(true, onClose, containerColor = c.popover) {
        path.lastOrNull()?.let { page ->
            DropdownMenuItem({ Text(page.label, style = Type.scaled(15), color = c.muted) }, { path = path.dropLast(1) }, leadingIcon = { Symbol(Sym.Back, 15, tint = c.muted) })
            HorizontalDivider(color = c.border)
        }
        (path.lastOrNull()?.sub ?: root).forEach { item ->
            val ink = if (item.destructive) c.danger else c.fg
            DropdownMenuItem(
                text = {
                    Column {
                        Text(item.label, style = Type.scaled(16), color = ink)
                        item.detail?.let { Text(it, style = Type.scaled(12), color = c.muted) }
                    }
                },
                onClick = { if (item.sub != null) path = path + item else { onClose(); item.run() } },
                leadingIcon = item.symbol?.let { { Symbol(it, 16, tint = ink) } },
                trailingIcon = if (item.sub != null) ({ Symbol(Sym.Forward, 13, tint = c.chevron) }) else null,
                enabled = item.enabled,
            )
        }
    }
}

/** A snooze time to offer: "In 1 hour", "Mon 9:00 AM". */
data class SnoozeChoice(val label: String, val time: String, val untilMs: Long)

/** The core knows the choices; the hour and the day are written with the clock of this phone. */
fun snoozeChoices(context: Context, nowMs: Long = System.currentTimeMillis(), zone: ZoneId = ZoneId.systemDefault()): List<SnoozeChoice> {
    val now = LocalDateTime.ofInstant(Instant.ofEpochMilli(nowMs), zone)
    // Empty options: the choices of the phone apps.
    return snoozePresets("", (now.dayOfWeek.value % 7).toUByte(), now.toLocalTime().toSecondOfDay().toUInt()).map { p ->
        val until = p.afterMinutes?.let { nowMs + it * 60_000 }
            ?: now.toLocalDate().plusDays(p.day).atTime((p.minuteOfDay / 60).toInt(), (p.minuteOfDay % 60).toInt()).atZone(zone).toInstant().toEpochMilli()
        val day = Instant.ofEpochMilli(until).atZone(zone).dayOfWeek.getDisplayName(TextStyle.SHORT, Locale.getDefault())
        val hour = DateFormat.getTimeFormat(context).format(Date(until))
        SnoozeChoice(p.label, if (p.withWeekday) "$day $hour" else hour, until)
    }
}

@Composable
fun snoozeItems(choices: List<SnoozeChoice>, onSnooze: (SnoozeChoice) -> Unit, onCustom: () -> Unit): List<MenuItem> =
    choices.map { MenuItem(it.label, detail = it.time) { onSnooze(it) } } + MenuItem(stringResource(R.string.chats_custom), run = onCustom)
