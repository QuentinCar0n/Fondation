package app.fondation.android.support

import app.fondation.android.data.SettingsStore
import app.fondation.android.ui.attachments.AssetUploads
import app.fondation.android.ui.attachments.ContextDraft
import app.fondation.android.ui.attachments.DraftFiles
import app.fondation.android.ui.attachments.LocalFile
import app.fondation.android.ui.composer.DraftKey
import app.fondation.android.ui.composer.MessageDraft
import java.io.File
import kotlinx.coroutines.CoroutineScope
import uniffi.fondation_client_core.TurnAttachment

/** A machine that takes every file but those named "bad". */
val TestUploads = AssetUploads { f, progress -> progress(0.5f); if (f.name.startsWith("bad")) null else TurnAttachment("hash-${f.name}", f.name, f.mime, f.bytes.toULong()) }

fun tempFile(name: String, mime: String, bytes: Int = 3): LocalFile = LocalFile(name, mime, File.createTempFile("draft", null).apply { deleteOnExit(); writeBytes(ByteArray(bytes)) })

/** A draft without a phone around it. */
fun testDraft(scope: CoroutineScope, settings: SettingsStore?, threadId: String = "t1", uploads: AssetUploads = TestUploads, hasAsset: suspend (String) -> Boolean = { true }): MessageDraft {
    val files = DraftFiles(uploads, scope)
    return MessageDraft(DraftKey(threadId), scope, files, ContextDraft(scope, { "env_1" }, { files.state.value.files.size }, hasAsset), { settings }) { name, text -> tempFile(name, "text/plain", text.length) }
}
