package app.fondation.android.ui.shell

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.core.content.IntentCompat
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.graphics.drawable.IconCompat
import app.fondation.android.MainActivity
import app.fondation.android.R
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import uniffi.fondation_client_core.AppLink
import uniffi.fondation_client_core.parseAppLink

/** Something the user shared with the app. It waits here until a project is chosen for it. */
data class IncomingShare(val text: String?, val files: List<Uri>) {
    /** Line under "Start a task". */
    val subtitle: String
        get() = when {
            files.isEmpty() -> text.orEmpty().lineSequence().first().take(80)
            files.size == 1 -> files.first().lastPathSegment ?: "1 file"
            else -> "${files.size} files"
        }
}

class ShareInbox {
    private val _current = MutableStateFlow<IncomingShare?>(null)
    val current: StateFlow<IncomingShare?> = _current.asStateFlow()
    fun put(share: IncomingShare) { _current.value = share }
    /**
     * The share goes to the draft of a project, once. Its files stay in [files] for the
     * attachments of that draft.
     */
    fun take(): IncomingShare? = _current.value.also { _current.value = null; files.value = it?.files.orEmpty() }

    val files = MutableStateFlow<List<Uri>>(emptyList())
}

/** What an intent asks the app to do. */
sealed interface AppRequest {
    /** From a notification. [hostId]: account id of the machine that sent it. */
    data class OpenThread(val threadId: String, val hostId: String?) : AppRequest
    data class Link(val link: AppLink, val raw: String) : AppRequest
    data class Share(val share: IncomingShare) : AppRequest
    /** A `fondation://` link this version does not know. */
    data class Unknown(val raw: String) : AppRequest
}

/** Reads an intent: a notification first, then a link, then a share. Null: a plain launch. */
fun Intent.toRequest(): AppRequest? {
    val thread = getStringExtra(MainActivity.EXTRA_THREAD_ID) ?: getStringExtra(MainActivity.EXTRA_THREAD_ID_FCM)
    if (!thread.isNullOrBlank()) return AppRequest.OpenThread(thread, getStringExtra(MainActivity.EXTRA_HOST_ID)?.takeIf { it.isNotBlank() })
    return when (action) {
        Intent.ACTION_VIEW -> dataString?.let(::linkRequest)
        Intent.ACTION_SEND, Intent.ACTION_SEND_MULTIPLE -> {
            val files = if (action == Intent.ACTION_SEND) listOfNotNull(IntentCompat.getParcelableExtra(this, Intent.EXTRA_STREAM, Uri::class.java))
            else IntentCompat.getParcelableArrayListExtra(this, Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
            val text = getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.takeIf { it.isNotBlank() }
            if (text == null && files.isEmpty()) null else AppRequest.Share(IncomingShare(text, files))
        }
        else -> null
    }
}

fun linkRequest(raw: String): AppRequest = when (val link = parseAppLink(raw)) {
    null -> AppRequest.Unknown(raw)
    is AppLink.Share -> AppRequest.Share(IncomingShare(link.text, emptyList()))
    else -> AppRequest.Link(link, raw)
}

/** Menu of the app icon: "New task" and the threads opened last. Written only when it changes. */
class AppShortcuts(private val context: Context) {
    private var shown: List<Pair<String, String>>? = null

    /** [threads]: id and title of each recent thread, newest first. */
    fun update(threads: List<Pair<String, String>>) {
        if (threads == shown) return
        val items = listOf(shortcut("new-task", context.getString(R.string.shortcut_new_task), "fondation://new", R.drawable.sym_edit_square)) +
            threads.map { (id, title) -> shortcut("thread:$id", title.trim().ifEmpty { context.getString(R.string.thread) }, "fondation://thread/$id", R.drawable.sym_chat_bubble) }
        if (ShortcutManagerCompat.setDynamicShortcuts(context, items)) shown = threads
    }

    private fun shortcut(id: String, label: String, link: String, icon: Int) = ShortcutInfoCompat.Builder(context, id)
        .setShortLabel(label).setIcon(IconCompat.createWithResource(context, icon))
        .setIntent(Intent(Intent.ACTION_VIEW, Uri.parse(link), context, MainActivity::class.java)).build()
}
