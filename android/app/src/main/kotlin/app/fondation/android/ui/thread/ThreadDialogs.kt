package app.fondation.android.ui.thread

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.message.quote.QuoteSheet
import app.fondation.android.ui.message.quote.QuoteSourceSheet
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type

/** Everything the thread shows over itself: the alerts of its commands, rename and delete, the quotes. */
@Composable
fun ThreadDialogs(scope: ThreadScope, actions: ScreenActions, quoteOpen: Boolean, onQuoteClosed: () -> Unit) {
    val alert by scope.commands.alert.collectAsStateWithLifecycle()
    val dialogs = scope.dialogs
    val state = scope.state
    alert?.let { a ->
        val retry = a.retry
        if (retry == null) InfoAlert(a.title.text(), a.message?.text(), scope.commands::dismissAlert)
        else FondationAlert(a.title.text(), a.message?.text(), scope.commands::dismissAlert, listOf(AlertButton(stringResource(R.string.retry), run = retry)), cancel = stringResource(R.string.cancel))
    }
    dialogs.rename?.let { name -> RenameDialog(name, { dialogs.rename = null }) { dialogs.rename = null; scope.commands.rename(it) } }
    dialogs.delete?.let { name ->
        FondationAlert(
            stringResource(R.string.delete_named, name), stringResource(R.string.delete_chat_detail), { dialogs.delete = null },
            listOf(AlertButton(stringResource(R.string.delete), destructive = true) { scope.commands.delete() }), cancel = stringResource(R.string.cancel),
        )
    }
    state.quoteChoices?.let { QuoteSourceSheet(it, scope::setQuote) { scope.setQuote(state.quote) } }
    val quote = state.quote
    if (quoteOpen && quote != null) {
        val room = QuoteDraft.MAX_INPUT - scope.composer.draft.text.value.length - quote.copy(comment = "").link("", scope.threadId).length
        QuoteSheet(
            quote.text, quote.place?.before.orEmpty(), quote.place?.after.orEmpty(), quote.comment, { scope.jumpTo(quote.itemId) }, onQuoteClosed,
            room = room, onComment = { scope.setQuote(quote.copy(comment = it)) }, onRemove = { scope.setQuote(null) },
        )
    }
    actions.sentQuote?.let { q -> QuoteSheet(q.text, q.prefix, q.suffix, q.comment.orEmpty(), { scope.jumpTo(q.messageId) }, { actions.sentQuote = null }) }
}

@Composable
private fun RenameDialog(name: String, onDismiss: () -> Unit, onRename: (String) -> Unit) {
    val c = Fondation.colors
    var text by remember { mutableStateOf(TextFieldValue(name, TextRange(0, name.length))) }
    val focus = remember { FocusRequester() }
    val label = stringResource(R.string.chat_title)
    LaunchedEffect(Unit) { runCatching { focus.requestFocus() } }
    AlertDialog(
        onDismissRequest = onDismiss, containerColor = c.popover, titleContentColor = c.fg,
        title = { Text(stringResource(R.string.rename_chat), style = Type.dynamic(17, androidx.compose.ui.text.font.FontWeight.SemiBold)) },
        text = {
            BasicTextField(
                text, { text = it }, Modifier.fillMaxWidth().focusRequester(focus).border(1.dp, c.control, Shapes.inner).padding(horizontal = 12.dp, vertical = 10.dp).semantics { contentDescription = label },
                textStyle = Type.dynamic(16).copy(color = c.fg), singleLine = true, cursorBrush = SolidColor(c.primary),
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { onRename(text.text) }),
                decorationBox = { field -> Box { if (text.text.isEmpty()) Text(label, style = Type.dynamic(16), color = c.muted); field() } },
            )
        },
        confirmButton = { TextButton({ onRename(text.text) }) { Text(stringResource(R.string.rename), color = c.primary) } },
        dismissButton = { TextButton(onDismiss) { Text(stringResource(R.string.cancel), color = c.primary) } },
    )
}
