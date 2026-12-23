package app.fondation.android.ui.message.markdown

import androidx.compose.runtime.staticCompositionLocalOf
import uniffi.fondation_client_core.MarkdownLink

/** What the content of a message asks of the screen it is on. */
interface MessageHost {
    /** Files named by a relative path are read in the folder of this thread. */
    val threadId: String?
    /** The project the paths belong to. */
    val projectId: String? get() = null
    /** The connection may read files of the machine. */
    val canReadFiles: Boolean get() = true

    fun openLink(link: MarkdownLink)
    fun openFile(path: String)
    /** The title of a thread a link opens, when it is known. */
    fun threadTitle(threadId: String): String? = null
    fun fullPath(path: String): String = path
    fun relativePath(path: String): String = path
    /** Reads the file on the machine and opens the share sheet. */
    fun shareFile(path: String)
    /** "Add to chat" of a picture: its name and its bytes. Null hides it, until the attachments area takes it. */
    val attach: ((name: String, load: suspend () -> java.io.File) -> Unit)? get() = null
    /** Null hides "Use template". */
    val useTemplate: ((String) -> Unit)? get() = null
}

/** What the rows of a reply add to the menu of a selection. Null: a text that is no reply. */
interface ReplyActions {
    fun cite(text: String)
    /** Null: no voice to read with. */
    val readFrom: ((String) -> Unit)?
    /** The actions of the whole message, for the replies without a bar. */
    val message: List<ReplyAction>
}

data class ReplyAction(val label: String, val run: () -> Unit)

/** Content without a thread: a plan to read, a description. Links to the web and to threads work. */
class PlainHost(private val open: (MarkdownLink) -> Unit) : MessageHost {
    override val threadId: String? = null
    override fun openLink(link: MarkdownLink) = open(link)
    override fun openFile(path: String) = Unit
    override fun shareFile(path: String) = Unit
}

val LocalMessageHost = staticCompositionLocalOf<MessageHost> { PlainHost {} }
val LocalReplyActions = staticCompositionLocalOf<ReplyActions?> { null }
