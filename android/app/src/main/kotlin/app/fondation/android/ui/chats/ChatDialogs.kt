package app.fondation.android.ui.chats

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DatePicker
import androidx.compose.material3.DatePickerDefaults
import androidx.compose.material3.DisplayMode
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TimeInput
import androidx.compose.material3.rememberDatePickerState
import androidx.compose.material3.rememberTimePickerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.FormField
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.Segments
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.DataType
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import java.time.Instant
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.ZoneOffset
import uniffi.fondation_client_core.customSnoozeMs

/** Alert that asks for one line of text. */
@Composable
fun TextAlert(title: String, label: String, initial: String, confirm: String, onDismiss: () -> Unit, message: String? = null, onConfirm: (String) -> Unit) {
    val c = Fondation.colors
    var value by remember { mutableStateOf(TextFieldValue(initial, TextRange(0, initial.length))) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { runCatching { focus.requestFocus() } }
    AlertDialog(
        onDismissRequest = onDismiss, containerColor = c.popover, titleContentColor = c.fg,
        title = { Text(title, style = DataType.headline) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                message?.let { Text(it, style = DataType.subheadline, color = c.muted) }
                OutlinedTextField(value, { value = it }, Modifier.fillMaxWidth().focusRequester(focus), label = { Text(label) }, singleLine = true)
            }
        },
        confirmButton = { TextButton({ onDismiss(); onConfirm(value.text) }) { Text(confirm, color = c.primary) } },
        dismissButton = { TextButton(onDismiss) { Text(stringResource(R.string.cancel), color = c.primary) } },
    )
}

/** "Custom snooze": a day and an hour, or a time from now. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CustomSnooze(onSnooze: (Long) -> Unit, onCancel: () -> Unit) {
    val c = Fondation.colors
    val zone = ZoneId.systemDefault()
    val start = remember { LocalDateTime.now().plusHours(1) }
    var byDuration by rememberSaveable { mutableStateOf(false) }
    var amount by rememberSaveable { mutableStateOf("1") }
    var unit by rememberSaveable { mutableStateOf("hours") }
    var error by rememberSaveable { mutableStateOf<Int?>(null) }
    val today = remember { start.minusHours(1).toLocalDate().atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli() }
    val day = rememberDatePickerState(
        start.toLocalDate().atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli(), initialDisplayMode = DisplayMode.Input,
        selectableDates = object : androidx.compose.material3.SelectableDates { override fun isSelectableDate(utcTimeMillis: Long) = utcTimeMillis >= today },
    )
    val time = rememberTimePickerState(start.hour, start.minute, android.text.format.DateFormat.is24HourFormat(LocalContext.current))
    fun submit() {
        val until = if (byDuration) customSnoozeMs(amount, unit)?.let { System.currentTimeMillis() + it }
        else day.selectedDateMillis?.let { Instant.ofEpochMilli(it).atZone(ZoneOffset.UTC).toLocalDate().atTime(time.hour, time.minute).atZone(zone).toInstant().toEpochMilli() }
        if (until == null || until <= System.currentTimeMillis()) error = if (byDuration) R.string.snooze_positive else R.string.snooze_future else onSnooze(until)
    }
    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).navigationBarsPadding(), Arrangement.spacedBy(16.dp)) {
        SheetHeader(
            stringResource(R.string.snooze_custom), leading = { RoundBarButton(Sym.Close, stringResource(R.string.snooze_cancel), onCancel, size = 15) },
            trailing = { LinkButton(stringResource(R.string.chats_snooze), ::submit, size = 16) },
        )
        Column(Modifier.padding(horizontal = 16.dp).padding(bottom = 16.dp), Arrangement.spacedBy(16.dp)) {
            Segments(
                listOf(false to stringResource(R.string.snooze_date_time), true to stringResource(R.string.snooze_duration)), byDuration,
                { byDuration = it; error = null }, label = stringResource(R.string.snooze_mode),
            )
            if (byDuration) {
                FormField(amount, { t -> amount = t.filter { it.isDigit() || it == '.' || it == ',' }.take(4); error = null }, stringResource(R.string.snooze_amount), keyboard = KeyboardOptions(keyboardType = KeyboardType.Decimal))
                Segments(
                    listOf("minutes" to stringResource(R.string.snooze_minutes), "hours" to stringResource(R.string.snooze_hours), "days" to stringResource(R.string.snooze_days)),
                    unit, { unit = it }, size = 14,
                )
            } else {
                val label = stringResource(R.string.chats_snooze_until)
                DatePicker(day, Modifier.semantics { contentDescription = label }, title = null, headline = null, showModeToggle = true, colors = DatePickerDefaults.colors(containerColor = c.screen))
                TimeInput(time, Modifier.padding(horizontal = 8.dp))
            }
            error?.let { Text(stringResource(it), style = Type.scaled(13), color = c.danger) }
        }
    }
}
