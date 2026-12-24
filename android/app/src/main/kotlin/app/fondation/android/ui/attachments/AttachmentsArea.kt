package app.fondation.android.ui.attachments

import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.ui.composer.ComposerAction
import app.fondation.android.ui.composer.DraftKey
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.shell.Route

/** Files and pictures of a message (ATT). */
val AttachmentsArea = Area("attachments") {
    screen<Route.AttachmentTray> { route ->
        val draft = remember(route) { graph.drafts.of(DraftKey(route.threadId, graph.newChat.state.value.project?.id.takeIf { route.threadId == null })) }
        val state by draft.files.state.collectAsStateWithLifecycle()
        AttachmentTray(
            TrayActions(
                state.room,
                // The composer behind opens them: this sheet is gone when their answer comes.
                Pickers({ draft.ask(ComposerAction.Camera) }, {}, { draft.ask(ComposerAction.Files) }), onPhotos = { uris -> draft.files.take { graph.drafts.intake.documents(uris) } },
                onPaste = { draft.ask(ComposerAction.Paste) },
                onConnectors = { navigator.open(Route.SettingsPage("Connectors")) }, onSkills = { draft.startSkill() },
            ),
            navigator::back,
        )
    }
    screen<Route.AttachmentPreview> { route ->
        val draft = remember(route) { graph.drafts.holding(route.attachmentId) }
        val file = remember(route) { draft?.files?.state?.value?.files?.firstOrNull { it.key == route.attachmentId } }
        // After a restart of the app the draft may be gone.
        if (draft == null || file == null) LaunchedEffect(route) { navigator.back() }
        else AttachmentPreview(file, draft.files.thumbs[file.key], graph.media, { draft.files.remove(file.key) }, navigator::back)
    }
}
