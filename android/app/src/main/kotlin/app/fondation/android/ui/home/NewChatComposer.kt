package app.fondation.android.ui.home

import android.net.Uri
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.attachments.ContextActions
import app.fondation.android.ui.attachments.ContextSheet
import app.fondation.android.ui.attachments.FilePhase
import app.fondation.android.ui.attachments.clipboardFiles
import app.fondation.android.ui.attachments.clipboardHasFile
import app.fondation.android.ui.attachments.rememberPickers
import app.fondation.android.ui.components.FondationSheet
import app.fondation.android.ui.components.SheetSize
import app.fondation.android.ui.composer.ComposerAction
import app.fondation.android.ui.composer.ComposerBox
import app.fondation.android.ui.composer.ComposerHost
import app.fondation.android.ui.composer.PermissionChoice
import app.fondation.android.ui.composer.PlusActions
import app.fondation.android.ui.composer.SendFacts
import app.fondation.android.ui.composer.modelPlan
import app.fondation.android.ui.composer.modelPrefs
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.ComposerContextReference
import uniffi.fondation_client_core.ConnectionState

/** The composer of a new chat: the one of a thread, with where the chat starts in its "+" on a phone. [waits]: why nothing can leave now. */
@Composable
fun NewChatComposer(viewModel: HomeViewModel, graph: AppGraph, navigator: Navigator, state: HomeState, place: PlaceState, waits: String?, branch: String, focus: FocusRequester) {
    val context = LocalContext.current
    val tablet = LocalTablet.current
    val draft by viewModel.draft.collectAsStateWithLifecycle()
    val prefs = rememberSetting { modelPrefs() }
    val choices by graph.machineCatalog.choices.collectAsStateWithLifecycle()
    val connection by graph.repository.connection.collectAsStateWithLifecycle()
    val book by graph.machines.state.collectAsStateWithLifecycle()
    val project = state.project
    val online = connection == ConnectionState.ONLINE
    LaunchedEffect(online, book.chosen) { if (online) graph.machineCatalog.load() }
    // The draft of another project has its own field, files and pickers.
    key(draft.key.id) {
        val picked by draft.picked.collectAsStateWithLifecycle()
        val mode by draft.mode.collectAsStateWithLifecycle()
        val text by draft.text.collectAsStateWithLifecycle()
        val files by draft.files.state.collectAsStateWithLifecycle()
        val contexts by draft.contexts.state.collectAsStateWithLifecycle()
        val plan = remember(choices, prefs, picked, project?.defaultProviderInstanceId) { modelPlan(choices, prefs, null, null, picked, project?.defaultProviderInstanceId) }
        LaunchedEffect(text) { if (text.isNotEmpty()) viewModel.edited() }
        val pasting = files.files.any { it.phase is FilePhase.Uploading && it.name.startsWith("pasted-text") }
        val empty = text.isBlank() && files.ready.isEmpty() && contexts.chips.isEmpty()
        // The list was read and holds nothing to answer with.
        val noModel = choices.providers.isNotEmpty() && choices.models.isEmpty()
        val held = waits ?: if (files.uploading) stringResource(R.string.home_wait_files) else null
        val facts = SendFacts(canSend = !empty && held == null && !noModel, sending = state.sending, blocked = held, simple = !prefs.advanced)
        val intake = graph.drafts.intake
        val pickers = rememberPickers(draft.files, intake)
        val paste = { uris: List<Uri> -> draft.files.take(uris.count { context.contentResolver.getType(it)?.startsWith("image/") == true }) { intake.documents(uris) }; Unit }
        val openModel = { navigator.open(Route.ThreadSettings()) }
        var opened by remember { mutableStateOf<ComposerContextReference?>(null) }
        LaunchedEffect(draft) {
            draft.actions.collect {
                when (it) {
                    ComposerAction.Send -> viewModel.send()
                    ComposerAction.Model -> openModel()
                    ComposerAction.Attach -> navigator.open(Route.AttachmentTray())
                    ComposerAction.Camera -> pickers.camera()
                    ComposerAction.Files -> pickers.files()
                    ComposerAction.Paste -> paste(clipboardFiles(context))
                    ComposerAction.Dictate -> runCatching { focus.requestFocus() }
                }
            }
        }
        val host = remember(draft, pickers, project?.id) {
            ComposerHost(
                graph.machineCatalog, graph.media, project?.id, onSend = { viewModel.send() }, onCommand = { }, onModel = openModel, onOpenFile = { navigator.open(Route.AttachmentPreview(it.key)) },
                onOpenContext = { opened = it }, onInstructions = { }, onContent = paste,
            )
        }
        if (noModel) Text(
            if (online) stringResource(R.string.home_no_model, book.current?.label ?: stringResource(R.string.env_picker_title)) else stringResource(R.string.home_no_model_away),
            Modifier.padding(horizontal = 24.dp, vertical = 4.dp), style = Type.scaled(15), color = Fondation.colors.muted,
        )
        val items = if (tablet) emptyList() else placeItems(graph, place, branch, navigator)
        val placeholder = stringResource(R.string.home_ask)
        ComposerBox(
            draft, host, facts, plan, prefs, choices,
            PlusActions(
                files.room, { clipboardHasFile(context) }, pickers.camera, pickers.photos, pickers.files, { paste(clipboardFiles(context)) }, { navigator.open(Route.SettingsPage("Connectors")) },
                { draft.startSkill(); runCatching { focus.requestFocus() } }, items,
            ),
            PermissionChoice(mode ?: project?.defaultRuntimeMode?.ifBlank { null } ?: "auto", choices.ceiling, prefs.advanced) { draft.mode.value = it }, null,
            placeholder = placeholder, label = placeholder, focus = focus,
        )
        opened?.let { ref ->
            FondationSheet({ opened = null }, size = SheetSize.Medium) {
                ContextSheet(ref, ContextActions(online, graph.media, { navigator.openThread(it) }, { }, { draft.contexts.remove(ref.contextId) }, skillPath = { null })) { opened = null }
            }
        }
    }
}
