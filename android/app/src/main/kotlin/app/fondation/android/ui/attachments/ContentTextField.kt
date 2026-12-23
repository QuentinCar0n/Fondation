package app.fondation.android.ui.attachments

import android.content.Context
import android.net.Uri
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.content.ReceiveContentListener
import androidx.compose.foundation.content.consume
import androidx.compose.foundation.content.contentReceiver
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.rememberTextFieldState
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.KeyboardCapitalization
import app.fondation.android.R
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.attachmentLimits

/**
 * What the field told and was not told back yet. The owner of the text answers each change a little
 * later: such an echo must not take back a letter typed since, while a text it sets itself must.
 */
class TextEchoes {
    private val waiting = ArrayDeque<String>()
    fun told(text: String) { waiting.addLast(text) }
    /** True when [value] is the owner's own, to write in the field. */
    fun isNew(value: String): Boolean {
        val at = waiting.lastIndexOf(value)
        if (at < 0) return true
        repeat(at + 1) { waiting.removeFirst() }
        return false
    }
}

/** Text field of several lines that also takes pictures and files, from the keyboard, a paste or a drop. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun ContentTextField(
    value: String, onValue: (String) -> Unit, placeholder: String, modifier: Modifier = Modifier, enabled: Boolean = true, maxLines: Int = Int.MAX_VALUE, label: String = placeholder,
    style: TextStyle = Type.dynamic(17), state: TextFieldState = rememberTextFieldState(value), scroll: ScrollState = rememberScrollState(), onContent: ((List<Uri>) -> Unit)? = null,
    /** Reads each change and answers the text the field must have: a paste may become something else. */
    accept: ((String) -> String)? = null,
) {
    val c = Fondation.colors
    val echoes = remember(state) { TextEchoes() }
    val tell by rememberUpdatedState(onValue)
    val reads by rememberUpdatedState(accept)
    LaunchedEffect(state) {
        var first = true
        snapshotFlow { state.text.toString() }.collect { text ->
            // What was typed between the first drawing and here is told too.
            if (first) { first = false; if (text == value) return@collect }
            val read = reads
            if (read == null) { echoes.told(text); tell(text) }
            else {
                val kept = read(text)
                echoes.told(kept)
                if (kept != text) state.setTextAndPlaceCursorAtEnd(kept)
            }
        }
    }
    LaunchedEffect(state, value) { if (echoes.isNew(value) && state.text.toString() != value) state.setTextAndPlaceCursorAtEnd(value) }
    val take by rememberUpdatedState(onContent)
    val receiver = remember {
        ReceiveContentListener { content ->
            val listener = take ?: return@ReceiveContentListener content
            val uris = mutableListOf<Uri>()
            // A text stays for the field, even when it comes with an address.
            val rest = content.consume { item -> (item.uri != null && item.text == null).also { if (it) uris += item.uri } }
            if (uris.isNotEmpty()) listener(uris)
            rest
        }
    }
    BasicTextField(
        state, modifier.then(if (onContent != null) Modifier.contentReceiver(receiver) else Modifier).semantics { contentDescription = label }, enabled = enabled, textStyle = style.copy(color = c.fg),
        keyboardOptions = KeyboardOptions(KeyboardCapitalization.Sentences, autoCorrectEnabled = true), lineLimits = TextFieldLineLimits.MultiLine(1, maxLines), cursorBrush = SolidColor(c.primary), scrollState = scroll,
        decorator = { field ->
            Box {
                if (state.text.isEmpty()) Text(placeholder, style = style, color = c.muted)
                field()
            }
        },
    )
}

/** The images of a paste in an answer: each at most 10 MB. The others stay when one cannot be read. */
suspend fun pastedImages(context: Context, intake: FileIntake, uris: List<Uri>): ReadFiles {
    val read = intake.photos(uris) { "pasted-image-${it + 1}" }
    val limit = attachmentLimits().maxImageBytes.toLong()
    val problems = mutableListOf<String>()
    if (read.warnings.isNotEmpty()) problems += context.getString(R.string.pasted_image_unreadable)
    val (fit, large) = read.files.partition { it.bytes <= limit }
    if (large.isNotEmpty()) problems += context.getString(R.string.pasted_image_too_large)
    return ReadFiles(fit, problems)
}
