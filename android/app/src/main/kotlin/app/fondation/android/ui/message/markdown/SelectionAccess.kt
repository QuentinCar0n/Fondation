@file:Suppress("INVISIBLE_MEMBER", "INVISIBLE_REFERENCE")

package app.fondation.android.ui.message.markdown

import androidx.compose.foundation.text.selection.Selection
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier

/**
 * The selection of one text, with its places in it. "Copy as Markdown", "Cite" and "Read from here"
 * need them, and the public `SelectionContainer` keeps them to itself: this file, and only this one,
 * uses the variant of Compose Foundation that takes the selection as a state. `SelectionTest` on a
 * device tells when an update of Compose changes it.
 */
@Stable
class TextSelection {
    private var selection by mutableStateOf<Selection?>(null)
    /** A long press that opened a menu must not select too. */
    var blocked = false

    /** First and last place of the selection, null without one. */
    val range: IntRange?
        get() = selection?.let {
            val (a, b) = it.start.offset to it.end.offset
            if (a == b) null else minOf(a, b) until maxOf(a, b)
        }

    fun clear() { selection = null }

    fun selectAll(length: Int) {
        val s = selection ?: return
        selection = Selection(s.start.copy(offset = 0), s.end.copy(offset = length, selectableId = s.start.selectableId), handlesCrossed = false)
    }

    @Composable
    fun Container(modifier: Modifier = Modifier, content: @Composable () -> Unit) {
        SelectionContainer(modifier, selection, { if (!blocked) selection = it }, content)
    }
}
